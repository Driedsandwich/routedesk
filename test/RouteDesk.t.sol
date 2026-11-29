// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {IOrderDecisions, SaleVault, PurchaseEscrow} from "../src/SaleVault.sol";
import {RequestDesk} from "../src/RequestDesk.sol";
import {DeskReactive} from "../src/DeskReactive.sol";
import {RouteClass, OrderStatus, ReviewReason, RoutePolicy} from "../src/RoutePolicy.sol";
import {MockBilling, MockCallbackProxy, MockSystem} from "./MockTransport.sol";

interface VmColdStorage {
    function coolSlot(address target, bytes32 slot) external;
}

contract RejectsNativeTransfers {
    receive() external payable {
        revert("Use claim");
    }
}

contract ExhaustsReceiveGas {
    receive() external payable {
        assembly ("memory-safe") {
            invalid()
        }
    }
}

contract RouteDeskTest is Test {
    VmColdStorage private constant COLD = VmColdStorage(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant BASE = 84532;
    address private constant SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint128 private constant SMALL = 0.001 ether;
    bytes32 private constant ITEM = "digital-postcard";
    bytes32 private constant SALE = keccak256("Sale(uint256,address,uint128,uint64)");
    bytes32 private constant REQUEST = keccak256("Request(uint256,string)");
    bytes32 private constant ROUTED = keccak256("Routed(uint256,uint8,uint16,uint64,bool)");
    bytes32 private constant STATE = keccak256("StateChanged(uint256,uint8)");
    bytes32 private constant CALLBACK = keccak256("Callback(uint256,address,uint64,bytes)");
    bytes32 private constant REVIEW = keccak256("ReviewNeeded(uint256,uint8,uint8,uint16)");
    address private constant BUYER = address(0xB0B);
    address private constant ROUTER = address(0xA1);
    address private constant STRANGER = address(0xBAD);

    SaleVault private vault;
    RequestDesk private desk;
    DeskReactive private rn;
    DeskReactive private rvm;
    MockCallbackProxy private proxy;
    MockSystem private system;

    function setUp() public {
        vm.warp(1_700_000_000);
        vm.deal(BUYER, 5 ether);
        vm.deal(address(this), 5 ether);
        proxy = new MockCallbackProxy();
        vault = new SaleVault(address(proxy));
        desk = new RequestDesk(vault, ROUTER);
        vault.setDesk(IOrderDecisions(address(desk)));
        vault.setPurchaseAllowance(BUYER, 10);
        rvm = new DeskReactive(address(desk), address(vault));

        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(payable(SYSTEM));
        rn = new DeskReactive(address(desk), address(vault));
    }

    function testOnlyNetworkInstanceSubscribesWithExactFilters() public view {
        assertFalse(rn.isReactVm());
        assertTrue(rvm.isReactVm());
        assertEq(system.subscriptionCount(address(rn)), 3);
        assertEq(system.subscriptionCount(address(rvm)), 0);
        checkFilter(0, address(vault), SALE);
        checkFilter(1, address(vault), STATE);
        checkFilter(2, address(desk), ROUTED);
    }

    function testRuntimeRejectsReactOnNetworkInstance() public {
        vm.expectRevert(bytes("VM only"));
        rn.react(blankLog());
    }

    function testRefundLoopPaysBuyerDuringCallback() public {
        uint256 id = saleAndRequest(SMALL, "Could you put the purchase money back in my account?");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        assertEq(payload, abi.encodeCall(SaleVault.refund, (address(0), id)));

        uint256 before = BUYER.balance;
        vm.recordLogs();
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        deliverStateLogs();
        (, OrderStatus mirrored,,) = rvm.orders(id);
        assertEq(uint8(mirrored), uint8(OrderStatus.Refunded));
        assertEq(BUYER.balance - before, SMALL);
        assertEq(vault.refundCredit(BUYER), 0);
        assertEq(vault.escrowed(), 0);
        assertEq(address(vault.escrow()).balance, 0);
        assertEq(address(vault).balance, 0);
    }

    function testRejectingBuyerGetsCreditAndCanClaimToAnotherWallet() public {
        vm.etch(BUYER, address(new RejectsNativeTransfers()).code);
        uint256 id = saleAndRequest(SMALL, "I would like my payment back.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(vault.refundCredit(BUYER), SMALL);

        vm.expectRevert(SaleVault.NoRefund.selector);
        vm.prank(STRANGER);
        vault.claimRefund(payable(STRANGER));

        vm.expectRevert(PurchaseEscrow.TransferFailed.selector);
        vm.prank(BUYER);
        vault.claimRefund(payable(BUYER));
        assertEq(vault.refundCredit(BUYER), SMALL);

        uint256 before = STRANGER.balance;
        vm.prank(BUYER);
        vault.claimRefund(payable(STRANGER));
        assertEq(STRANGER.balance - before, SMALL);
        assertEq(vault.totalRefundCredits(), 0);
        assertEq(address(vault.escrow()).balance, 0);
    }

    function testGasExhaustingBuyerStillGetsCreditUnderCallbackLimit() public {
        vm.etch(BUYER, address(new ExhaustsReceiveGas()).code);
        uint256 id = saleAndRequest(SMALL, "I would like my payment back.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(vault.refundCredit(BUYER), SMALL);
        assertEq(address(vault.escrow()).balance, SMALL);
    }

    function testProxySubtractsOverheadAndBillsAfterSuccessfulDelivery() public {
        vm.etch(BUYER, address(new ExhaustsReceiveGas()).code);
        uint256 id = saleAndRequest(SMALL, "I would like my payment back.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        fund(address(vault), 3 wei);
        proxy.configureDelivery(gasLimit - 40_000, 3 wei);
        vm.expectRevert();
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(vault.refundCredit(BUYER), 0);
        assertEq(proxy.credit(address(vault)), 0);
        assertEq(address(vault).balance, 3 wei);

        proxy.configureDelivery(25_000, 3 wei);
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(vault.refundCredit(BUYER), SMALL);
        assertEq(proxy.credit(address(vault)), 3 wei);
        assertEq(address(vault).balance, 0);
    }

    function testOnlyMerchantCanGrantFinitePurchasesEvenAfterRefund() public {
        vm.expectRevert(SaleVault.Unauthorized.selector);
        vm.prank(STRANGER);
        vault.setPurchaseAllowance(STRANGER, 1);
        vault.setPurchaseAllowance(BUYER, 1);
        uint256 id = saleAndRequest(SMALL, "Please refund my purchase.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(vault.purchaseAllowance(BUYER), 0);
        vm.expectRevert(SaleVault.NoPurchaseAllowance.selector);
        vm.prank(BUYER);
        vault.buy{value: SMALL}(ITEM);
        vm.deal(STRANGER, SMALL);
        vm.expectRevert(SaleVault.NoPurchaseAllowance.selector);
        vm.prank(STRANGER);
        vault.buy{value: SMALL}(ITEM);
    }

    function testDeskBindingCannotBeSetByOthersOrChanged() public {
        SaleVault unlinked = new SaleVault(address(proxy));
        RequestDesk linkedDesk = new RequestDesk(unlinked, ROUTER);
        IOrderDecisions binding = IOrderDecisions(address(linkedDesk));
        vm.expectRevert(SaleVault.Unauthorized.selector);
        vm.prank(STRANGER);
        unlinked.setDesk(binding);
        vm.expectRevert(SaleVault.InvalidDesk.selector);
        unlinked.setDesk(IOrderDecisions(address(desk)));
        unlinked.setDesk(binding);
        vm.expectRevert(SaleVault.InvalidDesk.selector);
        unlinked.setDesk(binding);
    }

    function testDailyAutomaticLimitAndRouteCadence() public {
        uint256 first = saleAndRequest(SMALL, "Please refund.");
        uint256 second = saleAndRequest(SMALL, "Please send a copy.");
        uint256 third = saleAndRequest(SMALL, "Please refund.");
        IReactive.LogRecord memory firstRoute = route(first, RouteClass.Refund, 9_900);
        bytes32 digest = desk.requestDigest(second);
        vm.expectRevert(RequestDesk.RouteTooSoon.selector);
        vm.prank(ROUTER);
        desk.route(second, RouteClass.Redeliver, 9_900, digest);
        vm.warp(block.timestamp + RoutePolicy.ROUTE_INTERVAL);
        // The Base reservation survives delivery of the same-day logs out of order.
        assertReview(
            reaction(route(second, RouteClass.Redeliver, 9_900)),
            second,
            ReviewReason.BuyerCooldown,
            RouteClass.Redeliver,
            9_900
        );
        callback(reaction(firstRoute));
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        callback(reaction(route(third, RouteClass.Refund, 9_900)));
        vm.warp(block.timestamp + vault.SUPPORT_WINDOW() + 1);
        vault.settle(second, payable(STRANGER));
    }

    function testExpiredAutomaticRefundBlocksSettlementAndCanBeRecovered() public {
        uint256 id = saleAndRequest(SMALL, "Please refund.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_900)));
        proxy.setDebt(address(vault), 1 wei);
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(vault)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        vault.recoverAutomaticAction(id);
        vm.warp(block.timestamp + vault.SUPPORT_WINDOW() + 1);
        vm.expectRevert(SaleVault.PendingAutomaticAction.selector);
        vault.settle(id, payable(STRANGER));
        uint256 before = BUYER.balance;
        vm.prank(STRANGER);
        vault.recoverAutomaticAction(id);
        assertEq(BUYER.balance - before, SMALL);
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        vault.recoverAutomaticAction(id);
    }

    function testExpiredAutomaticRedeliveryCanBeRecoveredBeforeSettlement() public {
        uint256 id = saleAndRequest(SMALL, "Please send another copy.");
        callback(reaction(route(id, RouteClass.Redeliver, 9_900)));
        vm.warp(block.timestamp + vault.SUPPORT_WINDOW() + 1);
        vm.expectRevert(SaleVault.PendingAutomaticAction.selector);
        vault.settle(id, payable(STRANGER));
        vault.recoverAutomaticAction(id);
        (,,, OrderStatus status, uint8 deliveries,) = vault.orders(id);
        assertEq(uint8(status), uint8(OrderStatus.Redelivered));
        assertEq(deliveries, 2);
        vault.settle(id, payable(STRANGER));
    }

    function testRedeliveryLoopRecordsNewSequenceAndMirrorState() public {
        uint256 id = saleAndRequest(SMALL, "Could you share a new link to my purchase?");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Redeliver, 9_900)));
        assertEq(payload, abi.encodeCall(SaleVault.redeliver, (address(0), id)));

        vm.recordLogs();
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        deliverStateLogs();
        (,,, OrderStatus status, uint8 deliveries, bytes32 item) = vault.orders(id);
        assertEq(uint8(status), uint8(OrderStatus.Redelivered));
        assertEq(deliveries, 2);
        assertEq(item, ITEM);
        (, OrderStatus mirrored,,) = rvm.orders(id);
        assertEq(uint8(mirrored), uint8(OrderStatus.Redelivered));
        assertEq(vault.escrowed(), SMALL);
    }

    function testModelReviewOnlyEmitsReviewEvent() public {
        uint256 id = saleAndRequest(SMALL, "I do not need another copy after all.");
        assertReview(
            reaction(route(id, RouteClass.Review, 9_999)), id, ReviewReason.ModelReview, RouteClass.Review, 9_999
        );
    }

    function testLowConfidenceOnlyEmitsReviewEvent() public {
        uint256 id = saleAndRequest(SMALL, "Would you repeat my delivery please?");
        assertReview(
            reaction(route(id, RouteClass.Redeliver, 8_499)),
            id,
            ReviewReason.LowConfidence,
            RouteClass.Redeliver,
            8_499
        );
    }

    function testExactConfidenceAndAmountBoundariesCanExecute() public {
        uint256 id = saleAndRequest(vault.AUTO_CAP(), "I want a refund.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 8_500)));
        uint256 before = BUYER.balance;
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(BUYER.balance - before, vault.AUTO_CAP());
    }

    function testAboveCapOnlyReviewsAndVaultEnforcesCapIndependently() public {
        uint256 id = saleAndRequest(vault.AUTO_CAP() + 1, "Please refund me.");
        assertReview(
            reaction(route(id, RouteClass.Refund, 10_000)), id, ReviewReason.AboveCap, RouteClass.Refund, 10_000
        );
        vm.expectRevert(SaleVault.AboveAutoCap.selector);
        proxy.deliver(
            address(vault), RoutePolicy.CALLBACK_GAS, abi.encodeCall(SaleVault.refund, (address(0), id)), address(this)
        );
        vm.expectRevert(SaleVault.AboveAutoCap.selector);
        proxy.deliver(
            address(vault),
            RoutePolicy.CALLBACK_GAS,
            abi.encodeCall(SaleVault.redeliver, (address(0), id)),
            address(this)
        );
    }

    function testDuplicateRefundAndCrossActionRevert() public {
        uint256 id = saleAndRequest(SMALL, "Please return the payment.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_800)));
        uint256 before = BUYER.balance;
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        proxy.deliver(address(vault), gasLimit, abi.encodeCall(SaleVault.redeliver, (address(0), id)), address(this));
        assertEq(BUYER.balance - before, SMALL);
    }

    function testDuplicateRedeliveryReverts() public {
        uint256 id = saleAndRequest(SMALL, "Send another copy please.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Redeliver, 9_800)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        proxy.deliver(address(vault), gasLimit, payload, address(this));
    }

    function testDuplicateRoutedReplayEmitsNothing() public {
        uint256 id = saleAndRequest(SMALL, "Give me my money back.");
        IReactive.LogRecord memory log = route(id, RouteClass.Refund, 9_000);
        callback(reaction(log));
        assertEq(reaction(log).length, 0);
    }

    function testForgedRoutedAndSaleAndWrongChainOrTopicAreIgnored() public {
        uint256 id = saleAndRequest(SMALL, "Give me my money back.");
        IReactive.LogRecord memory log = route(id, RouteClass.Refund, 9_000);
        log._contract = STRANGER;
        vm.expectRevert(MockSystem.NoMatchingSubscription.selector);
        system.dispatch(address(rn), rvm, log);
        vm.recordLogs();
        rvm.react(log);
        log._contract = address(desk);
        log.chain_id = 11155111;
        rvm.react(log);
        log.chain_id = BASE;
        log.topic_0 = uint256(SALE);
        rvm.react(log);
        log.topic_0 = uint256(STATE);
        log.data = abi.encode(OrderStatus.Settled);
        rvm.react(log);
        assertEq(vm.getRecordedLogs().length, 0);

        (, OrderStatus status, bool decided,) = rvm.orders(id);
        assertEq(uint8(status), uint8(OrderStatus.Open));
        assertFalse(decided);
    }

    function testMalformedRoutedCannotConsumeOrder() public {
        uint256 id = saleAndRequest(SMALL, "I need my money back.");
        IReactive.LogRecord memory log = route(id, RouteClass.Refund, 9_000);
        bytes memory correct = log.data;
        log.data = hex"01";
        assertEq(reaction(log).length, 0);
        log.data = abi.encode(3, 9_000, block.timestamp, true);
        assertEq(reaction(log).length, 0);
        log.data = abi.encode(1, 65_536, block.timestamp, true);
        assertEq(reaction(log).length, 0);
        log.data = correct;
        callback(reaction(log));
    }

    function testMissingSaleAndStateBeforeSaleFailClosed() public {
        (uint256 id, IReactive.LogRecord memory sale) = newSale(SMALL);
        request(id, "Please send another copy.");
        IReactive.LogRecord memory routed = route(id, RouteClass.Redeliver, 9_900);
        assertReview(reaction(routed), id, ReviewReason.MissingSale, RouteClass.Redeliver, 9_900);
        reaction(sale);
        assertEq(reaction(routed).length, 0);

        vm.warp(block.timestamp + RoutePolicy.ROUTE_INTERVAL);
        (id, sale) = newSale(SMALL);
        request(id, "I want my money back.");
        routed = route(id, RouteClass.Refund, 9_900);
        IReactive.LogRecord memory stateLog = sale;
        stateLog.topic_0 = uint256(STATE);
        stateLog.data = abi.encode(OrderStatus.Settled);
        reaction(stateLog);
        // Memory struct assignment aliases; restore the original event.
        stateLog.topic_0 = uint256(SALE);
        stateLog.data = abi.encode(SMALL, block.timestamp + vault.SUPPORT_WINDOW());
        reaction(stateLog);
        assertReview(reaction(routed), id, ReviewReason.NotOpen, RouteClass.Refund, 9_900);
    }

    function testSaleReplayCannotChangeAmount() public {
        uint256 id = saleAndRequest(vault.AUTO_CAP() + 1, "Please refund me.");
        IReactive.LogRecord memory duplicate = blankLog();
        duplicate._contract = address(vault);
        duplicate.topic_0 = uint256(SALE);
        duplicate.topic_1 = id;
        duplicate.topic_2 = uint160(BUYER);
        duplicate.data = abi.encode(1, block.timestamp + 1);
        reaction(duplicate);
        assertReview(reaction(route(id, RouteClass.Refund, 9_999)), id, ReviewReason.AboveCap, RouteClass.Refund, 9_999);
    }

    function testOnlyBuyerCanRequestAndOnlyOnce() public {
        (uint256 id,) = newSale(SMALL);
        vm.expectRevert(RequestDesk.NotBuyer.selector);
        vm.prank(STRANGER);
        desk.request(id, "Please refund.");
        request(id, "Please refund.");
        vm.expectRevert(RequestDesk.RequestExists.selector);
        request(id, "Send another copy.");
    }

    function testRequestEventAndTextBoundaries() public {
        (uint256 id,) = newSale(SMALL);
        string memory limit = asciiText(240);
        vm.recordLogs();
        request(id, limit);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], REQUEST);
        assertEq(uint256(logs[0].topics[1]), id);
        assertEq(abi.decode(logs[0].data, (string)), limit);
    }

    function testInvalidTextDoesNotConsumeRequest() public {
        (uint256 id,) = newSale(SMALL);
        vm.expectRevert(RequestDesk.InvalidText.selector);
        request(id, "");
        vm.expectRevert(RequestDesk.InvalidText.selector);
        request(id, " . 123");
        vm.expectRevert(RequestDesk.InvalidText.selector);
        request(id, asciiText(241));
        vm.expectRevert(RequestDesk.InvalidText.selector);
        request(id, unicode"返金");
        vm.expectRevert(RequestDesk.InvalidText.selector);
        request(id, "please\nrefund");
        request(id, "Please refund.");
    }

    function testRouterCannotInventOrdersOrChangeDecision() public {
        (uint256 id,) = newSale(SMALL);
        bytes32 digest;
        vm.expectRevert(RequestDesk.NoRequest.selector);
        vm.prank(ROUTER);
        desk.route(id, RouteClass.Refund, 9_999, digest);
        request(id, "Please refund.");
        vm.expectRevert(RequestDesk.NotRouter.selector);
        vm.prank(STRANGER);
        desk.route(id, RouteClass.Refund, 9_999, digest);
        digest = desk.requestDigest(id);
        vm.expectRevert(RequestDesk.InvalidConfidence.selector);
        vm.prank(ROUTER);
        desk.route(id, RouteClass.Refund, 10_001, digest);
        vm.expectRevert(RequestDesk.RequestChanged.selector);
        vm.prank(ROUTER);
        desk.route(id, RouteClass.Refund, 9_999, bytes32(0));
        route(id, RouteClass.Review, 0);
        vm.expectRevert(RequestDesk.AlreadyRouted.selector);
        vm.prank(ROUTER);
        desk.route(id, RouteClass.Refund, 9_999, digest);
    }

    function testRouterCannotHoldMerchantRoleOrListOrInvokeCallbacks() public {
        vm.expectRevert(RequestDesk.InvalidSetup.selector);
        new RequestDesk(vault, address(this));
        vm.expectRevert(SaleVault.Unauthorized.selector);
        vm.prank(ROUTER);
        vault.listItem(ITEM, SMALL);
        vm.expectRevert(bytes("Authorized sender only"));
        vm.prank(ROUTER);
        vault.refund(address(this), 1);
    }

    function testCallbackRequiresBothProxyAndRvmId() public {
        uint256 id = saleAndRequest(SMALL, "Could you resend the file?");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Redeliver, 9_900)));
        vm.expectRevert(bytes("Authorized sender only"));
        vm.prank(STRANGER);
        vault.redeliver(address(this), id);
        vm.expectRevert(bytes("Authorized RVM ID only"));
        proxy.deliver(address(vault), gasLimit, payload, STRANGER);
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        proxy.deliver(address(vault), gasLimit, abi.encodeCall(SaleVault.refund, (address(0), id)), address(this));
        (,,, OrderStatus status,,) = vault.orders(id);
        assertEq(uint8(status), uint8(OrderStatus.Open));
    }

    function testOnlyVendorCanChargeAndEscrowIsIsolatedFromBilling() public {
        saleAndRequest(SMALL, "Please refund.");
        vm.expectRevert(bytes("Authorized sender only"));
        vault.pay(1);
        vm.expectRevert(bytes("Insufficient funds"));
        proxy.charge(vault, 1);
        PurchaseEscrow escrow = vault.escrow();
        vm.expectRevert(PurchaseEscrow.OnlyVault.selector);
        escrow.release(payable(STRANGER), 1);
        fund(address(vault), 2 wei);
        proxy.charge(vault, 2 wei);
        assertEq(address(vault).balance, 0);
        assertEq(address(vault.escrow()).balance, SMALL);
    }

    function testTimestampBoundaryAndMerchantSettlement() public {
        (uint256 id,) = newSale(SMALL);
        (,, uint64 supportUntil,,,) = vault.orders(id);
        vm.warp(supportUntil);
        request(id, "Please return the funds.");
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        vault.settle(id, payable(STRANGER));
        vm.warp(supportUntil + 1);
        bytes32 digest = desk.requestDigest(id);
        vm.expectRevert(RequestDesk.OrderUnavailable.selector);
        vm.prank(ROUTER);
        desk.route(id, RouteClass.Refund, 9_000, digest);
        vm.expectRevert(SaleVault.Unauthorized.selector);
        vm.prank(ROUTER);
        vault.settle(id, payable(STRANGER));
        uint256 balance = STRANGER.balance;
        vault.settle(id, payable(STRANGER));
        assertEq(STRANGER.balance - balance, SMALL);
        assertEq(vault.escrowed(), 0);
    }

    function testExpiredRequestAndDelayedCallbackAreRejected() public {
        uint256 id = saleAndRequest(SMALL, "Please give me my money back.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_500)));
        (uint256 other,) = newSale(SMALL);
        vm.warp(block.timestamp + vault.SUPPORT_WINDOW() + 1);
        vm.expectRevert(RequestDesk.OrderUnavailable.selector);
        request(other, "Please refund.");
        vm.expectRevert(SaleVault.IneligibleOrder.selector);
        proxy.deliver(address(vault), gasLimit, payload, address(this));
    }

    function testReactiveDebtBlocksTransportUntilCovered() public {
        uint256 id = saleAndRequest(SMALL, "Give me my money back.");
        IReactive.LogRecord memory log = route(id, RouteClass.Refund, 9_000);
        system.setDebt(address(rn), 3 wei);
        vm.expectRevert(bytes("Insufficient funds"));
        rn.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(rn)));
        system.dispatch(address(rn), rvm, log);
        fund(address(rn), 5 wei);
        rn.coverDebt();
        assertEq(system.debt(address(rn)), 0);
        assertEq(address(rn).balance, 2 wei);
        callback(reaction(log));
    }

    function testProxyDebtBlocksUntilCoveredWithoutTouchingEscrow() public {
        uint256 id = saleAndRequest(SMALL, "Give me my money back.");
        (uint64 gasLimit, bytes memory payload) = callback(reaction(route(id, RouteClass.Refund, 9_000)));
        proxy.setDebt(address(vault), 3 wei);
        vm.expectRevert(bytes("Insufficient funds"));
        vault.coverDebt();
        vm.expectRevert(abi.encodeWithSelector(MockBilling.OutstandingDebt.selector, address(vault)));
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        fund(address(vault), 4 wei);
        vault.coverDebt();
        assertEq(proxy.debt(address(vault)), 0);
        assertEq(address(vault).balance, 1 wei);
        assertEq(address(vault.escrow()).balance, SMALL);
        uint256 before = BUYER.balance;
        proxy.deliver(address(vault), gasLimit, payload, address(this));
        assertEq(BUYER.balance - before, SMALL);
    }

    function testFuzzPolicyBoundaries(uint128 amountSeed, uint16 confidenceSeed, bool refund) public {
        uint128 amount = uint128(bound(amountSeed, 1, 2 * vault.AUTO_CAP()));
        uint16 confidence = uint16(bound(confidenceSeed, 0, 10_000));
        RouteClass class = refund ? RouteClass.Refund : RouteClass.Redeliver;
        uint256 id = saleAndRequest(amount, "I need help with the order.");
        Vm.Log[] memory logs = reaction(route(id, class, confidence));
        if (confidence < 8_500) {
            assertReview(logs, id, ReviewReason.LowConfidence, class, confidence);
        } else if (amount > vault.AUTO_CAP()) {
            assertReview(logs, id, ReviewReason.AboveCap, class, confidence);
        } else {
            callback(logs);
        }
    }

    function testGasReactAndDestinationCalls() public {
        uint256 refundId = saleAndRequest(SMALL, "Please refund.");
        uint256 redeliverId = saleAndRequest(SMALL, "Please send another copy.");
        uint256 pullId = saleAndRequest(SMALL, "Return my payment.");
        IReactive.LogRecord memory refundLog = route(refundId, RouteClass.Refund, 9_900);
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        IReactive.LogRecord memory redeliverLog = route(redeliverId, RouteClass.Redeliver, 9_900);
        vm.warp(block.timestamp + 1 days);
        route(pullId, RouteClass.Refund, 9_900);
        measureRoute("react() refund (local EVM, cold storage)", refundId, refundLog);
        measureRoute("react() redeliver (local EVM, cold storage)", redeliverId, redeliverLog);
        measureCallback("refund() direct payout (local EVM)", refundId, SaleVault.refund.selector);
        measureCallback("redeliver() (local EVM)", redeliverId, SaleVault.redeliver.selector);
        vm.etch(BUYER, address(new ExhaustsReceiveGas()).code);
        measureCallback("refund() fallback after receive gas exhaustion (local EVM)", pullId, SaleVault.refund.selector);
    }

    function measureRoute(string memory label, uint256 id, IReactive.LogRecord memory log) private {
        assertEq(log.topic_1, id);
        uint256 checkpoint = vm.snapshotState();
        vm.record();
        rvm.react(log);
        (bytes32[] memory reads,) = vm.accesses(address(rvm));
        assertTrue(vm.revertToStateAndDelete(checkpoint));
        for (uint256 i; i < reads.length; ++i) COLD.coolSlot(address(rvm), reads[i]);
        rvm.react(log);
        emit log_named_uint(label, vm.lastCallGas().gasTotalUsed);
    }

    function measureCallback(string memory label, uint256 id, bytes4 selector) private {
        // Read the touched slots from a revertible sample and cool them before measurement.
        uint256 checkpoint = vm.snapshotState();
        vm.record();
        vm.prank(address(proxy));
        (bool success,) = address(vault).call(abi.encodeWithSelector(selector, address(this), id));
        assertTrue(success);
        (bytes32[] memory reads,) = vm.accesses(address(vault));
        (bytes32[] memory deskReads,) = vm.accesses(address(desk));
        assertTrue(vm.revertToStateAndDelete(checkpoint));
        for (uint256 i; i < reads.length; ++i) COLD.coolSlot(address(vault), reads[i]);
        for (uint256 i; i < deskReads.length; ++i) COLD.coolSlot(address(desk), deskReads[i]);
        vm.prank(address(proxy));
        (success,) = address(vault).call(abi.encodeWithSelector(selector, address(this), id));
        uint256 used = vm.lastCallGas().gasTotalUsed;
        assertTrue(success);
        emit log_named_uint(label, used);
    }

    function asciiText(uint256 length) private pure returns (string memory) {
        bytes memory text = new bytes(length);
        for (uint256 i; i < length; ++i) text[i] = bytes1("a");
        return string(text);
    }

    function saleAndRequest(uint128 amount, string memory text) private returns (uint256 id) {
        IReactive.LogRecord memory sale;
        (id, sale) = newSale(amount);
        assertEq(reaction(sale).length, 0);
        request(id, text);
    }

    function newSale(uint128 amount) private returns (uint256 id, IReactive.LogRecord memory entry) {
        vault.listItem(ITEM, amount);
        vm.recordLogs();
        vm.prank(BUYER);
        id = vault.buy{value: amount}(ITEM);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], SALE);
        entry = record(logs[0]);
    }

    function request(uint256 id, string memory text) private {
        vm.prank(BUYER);
        desk.request(id, text);
    }

    function route(uint256 id, RouteClass class, uint16 confidence) private returns (IReactive.LogRecord memory) {
        bytes32 digest = desk.requestDigest(id);
        vm.recordLogs();
        vm.prank(ROUTER);
        desk.route(id, class, confidence, digest);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], ROUTED);
        return record(logs[0]);
    }

    function blankLog() private view returns (IReactive.LogRecord memory log) {
        log.chain_id = BASE;
        log.block_number = block.number;
    }

    function record(Vm.Log memory entry) private view returns (IReactive.LogRecord memory log) {
        log = blankLog();
        log._contract = entry.emitter;
        log.topic_0 = uint256(entry.topics[0]);
        if (entry.topics.length > 1) log.topic_1 = uint256(entry.topics[1]);
        if (entry.topics.length > 2) log.topic_2 = uint256(entry.topics[2]);
        if (entry.topics.length > 3) log.topic_3 = uint256(entry.topics[3]);
        log.data = entry.data;
    }

    function reaction(IReactive.LogRecord memory log) private returns (Vm.Log[] memory) {
        vm.recordLogs();
        system.dispatch(address(rn), rvm, log);
        return vm.getRecordedLogs();
    }

    function deliverStateLogs() private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 2);
        assertEq(logs[0].topics[0], STATE);
        assertEq(reaction(record(logs[0])).length, 0);
    }

    function callback(Vm.Log[] memory logs) private view returns (uint64 gasLimit, bytes memory payload) {
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(rvm));
        assertEq(logs[0].topics[0], CALLBACK);
        assertEq(uint256(logs[0].topics[1]), BASE);
        assertEq(address(uint160(uint256(logs[0].topics[2]))), address(vault));
        gasLimit = uint64(uint256(logs[0].topics[3]));
        assertEq(gasLimit, RoutePolicy.CALLBACK_GAS);
        payload = abi.decode(logs[0].data, (bytes));
    }

    function assertReview(Vm.Log[] memory logs, uint256 id, ReviewReason reason, RouteClass class, uint16 confidence)
        private
        view
    {
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(rvm));
        assertEq(logs[0].topics[0], REVIEW);
        assertEq(uint256(logs[0].topics[1]), id);
        assertEq(logs[0].data, abi.encode(reason, class, confidence));
    }

    function checkFilter(uint256 i, address emitter, bytes32 topic) private view {
        (uint256 chain, address filter, uint256 t0, uint256 t1, uint256 t2, uint256 t3) =
            system.subscriptions(address(rn), i);
        assertEq(chain, BASE);
        assertEq(filter, emitter);
        assertEq(bytes32(t0), topic);
        assertEq(t1, IGNORE);
        assertEq(t2, IGNORE);
        assertEq(t3, IGNORE);
    }

    function fund(address target, uint256 amount) private {
        (bool ok,) = target.call{value: amount}("");
        assertTrue(ok);
    }
}
