// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {OrderStatus, RouteClass, RoutePolicy} from "./RoutePolicy.sol";

interface IOrderDecisions {
    function vault() external view returns (address);
    function automaticAction(uint256 orderId) external view returns (RouteClass);
}

/// @dev Holds purchase funds and refund credits for the vault.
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

contract SaleVault {
    error Unauthorized();
    error InvalidSale();
    error IneligibleOrder();
    error AboveAutoCap();
    error NoRefund();
    error InvalidCallbackRecipient();
    error InvalidDesk();
    error NoPurchaseAllowance();
    error PendingAutomaticAction();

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
    event PurchaseAllowanceSet(address indexed buyer, uint256 remaining);
    event AutomaticActionRecovered(uint256 indexed orderId, RouteClass class);

    address public immutable merchant;
    PurchaseEscrow public immutable escrow;
    IOrderDecisions public desk;
    address public callbackRecipient;
    uint256 public nextOrderId = 1;
    uint256 public escrowed;
    uint256 public totalRefundCredits;
    mapping(bytes32 item => uint128 price) public prices;
    mapping(uint256 orderId => Order order) public orders;
    mapping(address buyer => uint256 amount) public refundCredit;
    mapping(address buyer => uint256 remaining) public purchaseAllowance;

    constructor() {
        merchant = msg.sender;
        escrow = new PurchaseEscrow();
    }

    modifier onlyMerchant() {
        if (msg.sender != merchant) revert Unauthorized();
        _;
    }

    modifier onlyCallbackRecipient() {
        if (msg.sender != callbackRecipient) revert Unauthorized();
        _;
    }

    function setDesk(IOrderDecisions desk_) external onlyMerchant {
        if (address(desk) != address(0) || address(desk_).code.length == 0 || desk_.vault() != address(this)) {
            revert InvalidDesk();
        }
        desk = desk_;
    }

    function setCallbackRecipient(address recipient) external onlyMerchant {
        if (callbackRecipient != address(0) || recipient.code.length == 0) revert InvalidCallbackRecipient();
        callbackRecipient = recipient;
    }

    function setPurchaseAllowance(address buyer, uint256 remaining) external onlyMerchant {
        if (address(desk) == address(0) || buyer == address(0)) revert InvalidSale();
        purchaseAllowance[buyer] = remaining;
        emit PurchaseAllowanceSet(buyer, remaining);
    }

    function listItem(bytes32 item, uint128 price) external onlyMerchant {
        if (item == bytes32(0)) revert InvalidSale();
        prices[item] = price;
    }

    function buy(bytes32 item) external payable returns (uint256 orderId) {
        uint128 amount = prices[item];
        if (amount == 0 || msg.value != amount) revert InvalidSale();
        uint256 remaining = purchaseAllowance[msg.sender];
        if (remaining == 0) revert NoPurchaseAllowance();
        purchaseAllowance[msg.sender] = remaining - 1;
        uint64 at = _timestamp();
        uint64 supportUntil = at + SUPPORT_WINDOW;
        orderId = nextOrderId++;
        orders[orderId] = Order(msg.sender, amount, supportUntil, OrderStatus.Open, 1, item);
        escrowed += amount;
        emit Sale(orderId, msg.sender, amount, supportUntil);
        emit Delivery(orderId, msg.sender, item, 1, at);
        escrow.deposit{value: amount}();
    }

    function supportOpen(uint256 orderId) external view returns (address buyer, bool open, uint128 amount) {
        Order storage order = orders[orderId];
        return (order.buyer, order.status == OrderStatus.Open && block.timestamp <= order.supportUntil, order.amount);
    }

    function refund(uint256 orderId) external onlyCallbackRecipient {
        _refund(orderId, _callbackOrder(orderId, RouteClass.Refund));
    }

    function _refund(uint256 orderId, Order storage order) private {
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

    function redeliver(uint256 orderId) external onlyCallbackRecipient {
        _redeliver(orderId, _callbackOrder(orderId, RouteClass.Redeliver));
    }

    function _redeliver(uint256 orderId, Order storage order) private {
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

    function recoverAutomaticAction(uint256 orderId) external {
        Order storage order = orders[orderId];
        if (order.status != OrderStatus.Open || block.timestamp <= order.supportUntil) revert IneligibleOrder();
        RouteClass class = desk.automaticAction(orderId);
        if (class == RouteClass.Review) revert IneligibleOrder();
        if (order.amount > AUTO_CAP) revert AboveAutoCap();
        if (class == RouteClass.Refund) _refund(orderId, order);
        else _redeliver(orderId, order);
        emit AutomaticActionRecovered(orderId, class);
    }

    function settle(uint256 orderId, address payable recipient) external onlyMerchant {
        Order storage order = orders[orderId];
        if (
            block.timestamp <= order.supportUntil
                || (order.status != OrderStatus.Open && order.status != OrderStatus.Redelivered)
        ) revert IneligibleOrder();
        if (order.status == OrderStatus.Open && desk.automaticAction(orderId) != RouteClass.Review) {
            revert PendingAutomaticAction();
        }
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

    function _callbackOrder(uint256 orderId, RouteClass class) private view returns (Order storage order) {
        order = orders[orderId];
        if (order.status != OrderStatus.Open || block.timestamp > order.supportUntil) revert IneligibleOrder();
        if (order.amount > AUTO_CAP) revert AboveAutoCap();
        if (desk.automaticAction(orderId) != class) revert IneligibleOrder();
    }
}
