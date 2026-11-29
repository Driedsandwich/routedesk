// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";
import {DeskCallback} from "./DeskCallback.sol";
import {OrderStatus, ReviewReason, RouteClass, RoutePolicy} from "./RoutePolicy.sol";

contract DeskReactive is AbstractReactive {
    error InvalidEndpoints();
    error Unauthorized();

    uint256 public constant SALE_TOPIC = uint256(keccak256("Sale(uint256,address,uint128,uint64)"));
    uint256 public constant STATE_TOPIC = uint256(keccak256("StateChanged(uint256,uint8)"));
    uint256 public constant ROUTED_TOPIC = uint256(keccak256("Routed(uint256,uint8,uint16,uint64,bool)"));
    uint128 public constant AUTO_CAP = RoutePolicy.AUTO_CAP;
    uint16 public constant MIN_CONFIDENCE = RoutePolicy.MIN_CONFIDENCE;

    struct Shadow {
        uint128 amount;
        OrderStatus status;
        bool decided;
        address buyer;
    }

    event ReviewNeeded(uint256 indexed orderId, ReviewReason reason, RouteClass class, uint16 confidence);
    event CallbackRequested(
        uint256 indexed orderId, uint256 indexed chainId, address indexed recipient, RouteClass class, uint64 gasLimit
    );

    address public immutable owner;
    address public immutable desk;
    address public immutable vault;
    address public callbackRecipient;
    mapping(uint256 orderId => Shadow shadow) public orders;
    mapping(address buyer => mapping(uint256 day => bool used)) private automaticDays;

    constructor(address desk_, address vault_) payable {
        if (desk_ == address(0) || vault_ == address(0) || desk_ == vault_) revert InvalidEndpoints();
        owner = msg.sender;
        desk = desk_;
        vault = vault_;
        SYSTEM.subscribe(RoutePolicy.BASE_CHAIN, vault_, SALE_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(RoutePolicy.BASE_CHAIN, vault_, STATE_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(RoutePolicy.BASE_CHAIN, desk_, ROUTED_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    function setCallbackRecipient(address recipient) external onlyOwner {
        if (recipient == address(0) || callbackRecipient != address(0)) revert InvalidEndpoints();
        callbackRecipient = recipient;
    }

    function coverDebt() external onlyOwner {
        _coverDebt();
    }

    function react(LogRecord calldata log_) external override onlySystem {
        if (log_.chainId != RoutePolicy.BASE_CHAIN || log_.topic1 == 0) return;
        if (log_.contractAddress == vault) {
            if (log_.topic0 == SALE_TOPIC) _sale(log_.topic1, log_.topic2, log_.data);
            if (log_.topic0 == STATE_TOPIC) _state(log_.topic1, log_.data);
        } else if (log_.contractAddress == desk && log_.topic0 == ROUTED_TOPIC) {
            _route(log_.topic1, log_.data);
        }
    }

    function _sale(uint256 id, uint256 buyerTopic, bytes calldata data) private {
        if (data.length != 64 || buyerTopic == 0 || buyerTopic > type(uint160).max) return;
        (uint256 amount, uint256 supportUntil) = abi.decode(data, (uint256, uint256));
        if (amount == 0 || amount > type(uint128).max || supportUntil > type(uint64).max) return;
        Shadow storage order = orders[id];
        if (order.amount != 0) return;
        order.amount = uint128(amount);
        order.buyer = address(uint160(buyerTopic));
        if (order.status == OrderStatus.Missing) order.status = OrderStatus.Open;
    }

    function _state(uint256 id, bytes calldata data) private {
        if (data.length != 32) return;
        uint256 status = abi.decode(data, (uint256));
        if (status < uint8(OrderStatus.Refunded) || status > uint8(OrderStatus.Settled)) return;
        Shadow storage order = orders[id];
        if (
            order.status == OrderStatus.Missing || order.status == OrderStatus.Open
                || (order.status == OrderStatus.Redelivered && status == uint8(OrderStatus.Settled))
        ) {
            order.status = OrderStatus(status);
        }
    }

    function _route(uint256 id, bytes calldata data) private {
        if (data.length != 128) return;
        (uint256 classWord, uint256 confidenceWord, uint256 routedAt, uint256 automatic) =
            abi.decode(data, (uint256, uint256, uint256, uint256));
        if (
            classWord > uint8(RouteClass.Redeliver) || confidenceWord > RoutePolicy.MAX_CONFIDENCE
                || routedAt > type(uint64).max || automatic > 1
        ) return;
        Shadow storage order = orders[id];
        if (order.decided) return;
        order.decided = true;
        RouteClass class = RouteClass(classWord);
        uint16 confidence = uint16(confidenceWord);
        uint256 day = routedAt / 1 days;

        if (class == RouteClass.Review) {
            emit ReviewNeeded(id, ReviewReason.ModelReview, class, confidence);
        } else if (confidence < MIN_CONFIDENCE) {
            emit ReviewNeeded(id, ReviewReason.LowConfidence, class, confidence);
        } else if (order.status == OrderStatus.Missing) {
            emit ReviewNeeded(id, ReviewReason.MissingSale, class, confidence);
        } else if (order.status != OrderStatus.Open) {
            emit ReviewNeeded(id, ReviewReason.NotOpen, class, confidence);
        } else if (order.amount > AUTO_CAP) {
            emit ReviewNeeded(id, ReviewReason.AboveCap, class, confidence);
        } else if (automatic == 0 || automaticDays[order.buyer][day]) {
            emit ReviewNeeded(id, ReviewReason.BuyerCooldown, class, confidence);
        } else {
            address recipient = callbackRecipient;
            if (recipient == address(0)) revert InvalidEndpoints();
            automaticDays[order.buyer][day] = true;
            bytes memory payload = class == RouteClass.Refund
                ? abi.encodeCall(DeskCallback.refund, (address(0), id))
                : abi.encodeCall(DeskCallback.redeliver, (address(0), id));
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: RoutePolicy.BASE_CHAIN,
                    recipient: recipient,
                    gasLimit: RoutePolicy.CALLBACK_GAS,
                    payload: payload
                })
            );
            emit CallbackRequested(id, RoutePolicy.BASE_CHAIN, recipient, class, RoutePolicy.CALLBACK_GAS);
        }
    }
}
