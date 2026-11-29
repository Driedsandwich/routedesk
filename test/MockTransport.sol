// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IReactive} from "reactive-lib/interfaces/IReactive.sol";
import {IPayer} from "reactive-lib/interfaces/IPayer.sol";

abstract contract MockBilling {
    error OutstandingDebt(address beneficiary);

    mapping(address => uint256) public debt;
    mapping(address => uint256) public credit;

    function setDebt(address beneficiary, uint256 amount) external {
        debt[beneficiary] = amount;
    }

    receive() external payable {
        uint256 due = debt[msg.sender];
        uint256 paid = msg.value < due ? msg.value : due;
        debt[msg.sender] = due - paid;
        credit[msg.sender] += msg.value - paid;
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

    struct Subscription {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    mapping(address => Subscription[]) public subscriptions;

    function subscribe(uint256 chainId, address emitter, uint256 topic0, uint256 topic1, uint256 topic2, uint256 topic3)
        external
    {
        subscriptions[msg.sender].push(Subscription(chainId, emitter, topic0, topic1, topic2, topic3));
    }

    function subscriptionCount(address subscriber) external view returns (uint256) {
        return subscriptions[subscriber].length;
    }

    function dispatch(address subscriber, IReactive reactiveVm, IReactive.LogRecord calldata log) external {
        _requirePaid(subscriber);
        Subscription[] storage filters = subscriptions[subscriber];
        for (uint256 i; i < filters.length; ++i) {
            Subscription storage filter = filters[i];
            if (log.chain_id == filter.chainId && log._contract == filter.emitter && log.topic_0 == filter.topic0) {
                reactiveVm.react(log);
                return;
            }
        }
        revert NoMatchingSubscription();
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

    function deliver(address target, uint64 gasLimit, bytes memory payload, address rvmId) external {
        _requirePaid(target);
        if (gasLimit <= overhead) revert CallbackGasTooLow();
        require(payload.length >= 36, "Missing RVM ID argument");
        assembly ("memory-safe") {
            mstore(add(payload, 36), rvmId)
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
