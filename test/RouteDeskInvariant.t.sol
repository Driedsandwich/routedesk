// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Test} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {DeskCallback} from "../src/DeskCallback.sol";
import {IOrderDecisions, SaleVault} from "../src/SaleVault.sol";
import {RequestDesk} from "../src/RequestDesk.sol";
import {OrderStatus, RouteClass, RoutePolicy} from "../src/RoutePolicy.sol";
import {MockCallbackProxy} from "./MockTransport.sol";

contract UnpayableWallet {
    receive() external payable {
        revert("No direct payouts");
    }
}

contract VaultHandler is Test {
    bytes32 private constant ITEM = "digital-postcard";
    SaleVault public immutable vault;
    RequestDesk private immutable desk;
    MockCallbackProxy private immutable proxy;
    DeskCallback private immutable recipient;
    address private constant REACTIVE = address(0xA4);
    address private constant ROUTER = address(0xB1);
    address[3] private buyers = [address(0xA1), address(0xA2), address(0xA3)];

    constructor(MockCallbackProxy proxy_) {
        proxy = proxy_;
        vm.etch(buyers[2], address(new UnpayableWallet()).code);
        vault = new SaleVault();
        desk = new RequestDesk(vault, ROUTER);
        recipient = new DeskCallback(IPayable(payable(address(proxy_))), REACTIVE, vault);
        vault.setDesk(IOrderDecisions(address(desk)));
        vault.setCallbackRecipient(address(recipient));
    }

    function buyer(uint256 index) external view returns (address) {
        return buyers[index];
    }

    function buy(uint256 buyerSeed, uint128 amountSeed) external {
        address customer = buyers[buyerSeed % buyers.length];
        uint128 amount = uint128(bound(amountSeed, 1, 2 * vault.AUTO_CAP()));
        vault.listItem(ITEM, amount);
        vault.setPurchaseAllowance(customer, 1);
        vm.deal(customer, customer.balance + amount);
        vm.prank(customer);
        vault.buy{value: amount}(ITEM);
    }

    function callback(uint256 orderSeed, bool refund) external {
        uint256 last = vault.nextOrderId() - 1;
        if (last == 0) return;
        uint256 id = 1 + orderSeed % last;
        (address customer, uint128 amount, uint64 until, OrderStatus status,,) = vault.orders(id);
        if (
            status != OrderStatus.Open || block.timestamp > until || amount > vault.AUTO_CAP()
                || block.timestamp < desk.nextRouteAt(customer) || desk.requested(id)
        ) return;
        RouteClass class = refund ? RouteClass.Refund : RouteClass.Redeliver;
        vm.prank(customer);
        desk.request(id, "Please help with my order.");
        bytes32 digest = desk.requestDigest(id);
        vm.prank(ROUTER);
        desk.route(id, class, 9_000, digest);
        if (desk.automaticAction(id) != class) return;
        bytes memory payload = refund
            ? abi.encodeCall(DeskCallback.refund, (address(0), id))
            : abi.encodeCall(DeskCallback.redeliver, (address(0), id));
        proxy.deliver(address(recipient), RoutePolicy.CALLBACK_GAS, payload, REACTIVE);
    }

    function claim(uint256 buyerSeed) external {
        address customer = buyers[buyerSeed % buyers.length];
        if (vault.refundCredit(customer) == 0) return;
        vm.prank(customer);
        vault.claimRefund(payable(buyers[0]));
    }

    function settle(uint256 orderSeed) external {
        uint256 last = vault.nextOrderId() - 1;
        if (last == 0) return;
        uint256 id = 1 + orderSeed % last;
        (,, uint64 until, OrderStatus status,,) = vault.orders(id);
        if (status != OrderStatus.Open && status != OrderStatus.Redelivered) return;
        if (block.timestamp <= until) vm.warp(until + 1);
        vault.settle(id, payable(buyers[0]));
    }
}

contract RouteDeskInvariantTest is Test {
    VaultHandler private handler;
    SaleVault private vault;

    function setUp() public {
        handler = new VaultHandler(new MockCallbackProxy());
        vault = handler.vault();
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = VaultHandler.buy.selector;
        selectors[1] = VaultHandler.callback.selector;
        selectors[2] = VaultHandler.claim.selector;
        selectors[3] = VaultHandler.settle.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector(address(handler), selectors));
    }

    function invariant_PurchasesAndRefundCreditsStayBacked() public view {
        uint256 activePrincipal;
        for (uint256 id = 1; id < vault.nextOrderId(); ++id) {
            (, uint128 amount,, OrderStatus status, uint8 deliveries,) = vault.orders(id);
            if (status == OrderStatus.Open || status == OrderStatus.Redelivered) activePrincipal += amount;
            if (status == OrderStatus.Refunded || deliveries == 2) assertLe(amount, vault.AUTO_CAP());
            if (status == OrderStatus.Refunded || status == OrderStatus.Open) assertEq(deliveries, 1);
            if (status == OrderStatus.Redelivered) assertEq(deliveries, 2);
        }
        uint256 expectedCredits;
        for (uint256 i; i < 3; ++i) {
            expectedCredits += vault.refundCredit(handler.buyer(i));
        }
        assertEq(vault.totalRefundCredits(), expectedCredits);
        assertEq(vault.escrowed(), activePrincipal);
        assertEq(address(vault.escrow()).balance, activePrincipal + expectedCredits);
    }
}
