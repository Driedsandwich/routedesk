// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {AbstractCallback} from "reactive-lib/abstract-base/AbstractCallback.sol";
import {OrderStatus, RoutePolicy} from "./RoutePolicy.sol";

/// @dev Keeps purchase funds out of AbstractPayer's native billing balance.
contract PurchaseEscrow {
    error OnlyVault();
    error TransferFailed();
    error InvalidRecipient();

    address private immutable vault = msg.sender;

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function deposit() external payable onlyVault {}

    /// @dev Bound receiver work so an unavailable wallet can receive a pull-payment credit.
    function tryRefund(address payable buyer, uint256 amount) external onlyVault returns (bool ok) {
        (ok,) = buyer.call{value: amount, gas: 25_000}("");
    }

    function release(address payable recipient, uint256 amount) external onlyVault {
        if (recipient == address(0)) revert InvalidRecipient();
        (bool ok,) = recipient.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}

contract SaleVault is AbstractCallback {
    error Unauthorized();
    error InvalidSale();
    error IneligibleOrder();
    error AboveAutoCap();
    error NoRefund();
    error InvalidProxy();

    uint64 public constant SUPPORT_WINDOW = 7 days;
    uint128 public constant AUTO_CAP = RoutePolicy.AUTO_CAP;

    struct Order {
        address buyer;
        uint128 amount;
        uint64 supportUntil;
        OrderStatus status;
        uint8 deliveries;
        bytes32 item;
    }

    event Sale(uint256 indexed orderId, address indexed buyer, uint128 amount, uint64 supportUntil);
    event Delivery(uint256 indexed orderId, address indexed buyer, bytes32 indexed item, uint8 sequence, uint64 at);
    event StateChanged(uint256 indexed orderId, OrderStatus status);
    event RefundCompleted(uint256 indexed orderId, address indexed buyer, uint128 amount, bool paidDirectly);
    event RefundClaimed(address indexed buyer, address indexed recipient, uint256 amount);

    address public immutable merchant;
    PurchaseEscrow public immutable escrow;
    uint256 public nextOrderId = 1;
    uint256 public escrowed;
    uint256 public totalRefundCredits;
    mapping(bytes32 item => uint128 price) public prices;
    mapping(uint256 orderId => Order order) public orders;
    mapping(address buyer => uint256 amount) public refundCredit;

    constructor(address proxy) AbstractCallback(proxy) {
        if (proxy == address(0)) revert InvalidProxy();
        merchant = msg.sender;
        escrow = new PurchaseEscrow();
    }

    modifier onlyMerchant() {
        if (msg.sender != merchant) revert Unauthorized();
        _;
    }

    function listItem(bytes32 item, uint128 price) external onlyMerchant {
        if (item == bytes32(0)) revert InvalidSale();
        prices[item] = price;
    }

    function buy(bytes32 item) external payable returns (uint256 orderId) {
        uint128 amount = prices[item];
        if (amount == 0 || msg.value != amount) revert InvalidSale();
        uint64 at = _timestamp();
        uint64 supportUntil = at + SUPPORT_WINDOW;
        orderId = nextOrderId++;
        orders[orderId] = Order(msg.sender, amount, supportUntil, OrderStatus.Open, 1, item);
        escrowed += amount;
        emit Sale(orderId, msg.sender, amount, supportUntil);
        emit Delivery(orderId, msg.sender, item, 1, at);
        escrow.deposit{value: amount}();
    }

    function supportOpen(uint256 orderId) external view returns (address buyer, bool open) {
        Order storage order = orders[orderId];
        return (order.buyer, order.status == OrderStatus.Open && block.timestamp <= order.supportUntil);
    }

    function refund(address rvmId, uint256 orderId) external authorizedSenderOnly rvmIdOnly(rvmId) {
        Order storage order = _callbackOrder(orderId);
        order.status = OrderStatus.Refunded;
        escrowed -= order.amount;
        emit StateChanged(orderId, OrderStatus.Refunded);
        bool paidDirectly = escrow.tryRefund(payable(order.buyer), order.amount);
        if (!paidDirectly) {
            totalRefundCredits += order.amount;
            refundCredit[order.buyer] += order.amount;
        }
        emit RefundCompleted(orderId, order.buyer, order.amount, paidDirectly);
    }

    function redeliver(address rvmId, uint256 orderId) external authorizedSenderOnly rvmIdOnly(rvmId) {
        Order storage order = _callbackOrder(orderId);
        order.status = OrderStatus.Redelivered;
        order.deliveries = 2;
        emit StateChanged(orderId, OrderStatus.Redelivered);
        emit Delivery(orderId, order.buyer, order.item, 2, _timestamp());
    }

    function claimRefund(address payable recipient) external {
        uint256 amount = refundCredit[msg.sender];
        if (amount == 0) revert NoRefund();
        refundCredit[msg.sender] = 0;
        totalRefundCredits -= amount;
        emit RefundClaimed(msg.sender, recipient, amount);
        escrow.release(recipient, amount);
    }

    function settle(uint256 orderId, address payable recipient) external onlyMerchant {
        Order storage order = orders[orderId];
        if (
            block.timestamp <= order.supportUntil
                || (order.status != OrderStatus.Open && order.status != OrderStatus.Redelivered)
        ) revert IneligibleOrder();
        order.status = OrderStatus.Settled;
        escrowed -= order.amount;
        emit StateChanged(orderId, OrderStatus.Settled);
        escrow.release(recipient, order.amount);
    }

    function _timestamp() private view returns (uint64) {
        // Base Sepolia timestamps fit in uint64.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(block.timestamp);
    }

    function _callbackOrder(uint256 orderId) private view returns (Order storage order) {
        order = orders[orderId];
        if (order.status != OrderStatus.Open || block.timestamp > order.supportUntil) revert IneligibleOrder();
        if (order.amount > AUTO_CAP) revert AboveAutoCap();
    }
}
