// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

enum RouteClass {
    Review,
    Refund,
    Redeliver
}
enum OrderStatus {
    Missing,
    Open,
    Refunded,
    Redelivered,
    Settled
}
enum ReviewReason {
    ModelReview,
    LowConfidence,
    AboveCap,
    MissingSale,
    NotOpen,
    BuyerCooldown
}

library RoutePolicy {
    uint256 internal constant BASE_CHAIN = 84532;
    uint128 internal constant AUTO_CAP = 0.01 ether;
    uint16 internal constant MIN_CONFIDENCE = 8500;
    uint16 internal constant MAX_CONFIDENCE = 10_000;
    uint64 internal constant CALLBACK_GAS = 1_000_000;
    uint64 internal constant ROUTE_INTERVAL = 10 seconds;

    function eligible(RouteClass class, uint16 confidence, uint128 amount) internal pure returns (bool) {
        return class != RouteClass.Review && confidence >= MIN_CONFIDENCE && amount <= AUTO_CAP;
    }
}
