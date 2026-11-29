// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {IPayer} from "@reactive/src/interfaces/IPayer.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

abstract contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;
    mapping(address => uint256) public credit;
    mapping(address => uint256) public deposits;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    receive() external payable {
        _applyPayment(msg.sender);
    }

    function depositTo(address beneficiary) external payable {
        deposits[beneficiary] += msg.value;
        _applyPayment(beneficiary);
    }

    function _applyPayment(address beneficiary) private {
        uint256 due = debt[beneficiary];
        uint256 paid = msg.value < due ? msg.value : due;
        debt[beneficiary] = due - paid;
        credit[beneficiary] += msg.value - paid;
    }

    function charge(IPayer payer, uint256 amount) external {
        payer.pay(amount);
    }

    function _requirePaid(address beneficiary) internal view {
        if (debt[beneficiary] != 0) revert OutstandingDebt(beneficiary);
    }
}

contract MockSystem is MockBilling {
    error NoMatchingSubscription();
    error CallbackGasTooLow();

    uint256 private constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    struct Subscription {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => Subscription[]) public subscriptions;
    mapping(address => ISystemContract.CallbackConfiguration_V_1_0[]) private callbacks;

    function subscribe(uint256 chainId, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        subscriptions[msg.sender].push(Subscription(chainId, emitter, topic0, topic1, topic2, topic3));
    }

    function unsubscribe(
        uint256 chainId,
        address emitter,
        uint256 topic0,
        uint256 topic1,
        uint256 topic2,
        uint256 topic3
    ) external {
        Subscription[] storage filters = subscriptions[msg.sender];
        for (uint256 i; i < filters.length; ++i) {
            Subscription storage filter = filters[i];
            if (
                filter.chainId == chainId && filter.emitter == emitter && filter.topic0 == topic0
                    && filter.topic1 == topic1 && filter.topic2 == topic2 && filter.topic3 == topic3
            ) {
                filters[i] = filters[filters.length - 1];
                filters.pop();
                return;
            }
        }
    }

    function subscriptionCount(address subscriber) external view returns (uint256) {
        return subscriptions[subscriber].length;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata callback_) external {
        _requirePaid(msg.sender);
        if (callback_.gasLimit < 100_000) revert CallbackGasTooLow();
        callbacks[msg.sender].push(callback_);
    }

    function callbackCount(address subscriber) external view returns (uint256) {
        return callbacks[subscriber].length;
    }

    function callbackRequest(address subscriber, uint256 index)
        external
        view
        returns (ISystemContract.CallbackConfiguration_V_1_0 memory)
    {
        return callbacks[subscriber][index];
    }

    function dispatch(address subscriber, IReactive.LogRecord calldata log) external {
        _requirePaid(subscriber);
        Subscription[] storage filters = subscriptions[subscriber];
        for (uint256 i; i < filters.length; ++i) {
            Subscription storage filter = filters[i];
            if (
                (filter.chainId == 0 || log.chainId == filter.chainId)
                    && (filter.emitter == address(0) || log.contractAddress == filter.emitter)
                    && _topicMatches(filter.topic0, log.topic0) && _topicMatches(filter.topic1, log.topic1)
                    && _topicMatches(filter.topic2, log.topic2) && _topicMatches(filter.topic3, log.topic3)
            ) {
                IReactive(payable(subscriber)).react(log);
                return;
            }
        }
        revert NoMatchingSubscription();
    }

    function _topicMatches(uint256 filter, uint256 topic) private pure returns (bool) {
        return filter == IGNORE || filter == topic;
    }
}

contract MockCallbackProxy is MockBilling {
    error CallbackGasTooLow();

    uint64 public overhead = 25_000;
    uint256 public deliveryFee;

    function configureDelivery(uint64 overhead_, uint256 fee) external {
        overhead = overhead_;
        deliveryFee = fee;
    }

    function deliver(address target, uint64 gasLimit, bytes memory payload, address reactiveSender) external {
        _requirePaid(target);
        if (gasLimit <= overhead) revert CallbackGasTooLow();
        require(payload.length >= 36, "Missing callback sender argument");
        assembly ("memory-safe") {
            mstore(add(payload, 36), reactiveSender)
        }
        (bool ok, bytes memory result) = target.call{gas: gasLimit - overhead}(payload);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        IPayer(payable(target)).pay(deliveryFee);
    }
}
