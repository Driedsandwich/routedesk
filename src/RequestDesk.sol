// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {SaleVault} from "./SaleVault.sol";
import {RouteClass, RoutePolicy} from "./RoutePolicy.sol";

contract RequestDesk {
    error InvalidSetup();
    error NotBuyer();
    error NotRouter();
    error OrderUnavailable();
    error InvalidText();
    error RequestExists();
    error NoRequest();
    error AlreadyRouted();
    error InvalidConfidence();

    uint256 public constant MAX_TEXT_BYTES = 240;

    struct Decision {
        bool routed;
        RouteClass class;
        uint16 confidence;
        uint64 routedAt;
    }

    // The order id is indexed so readers can efficiently find its request and route.
    event Request(uint256 indexed orderId, string text);
    event Routed(uint256 indexed orderId, RouteClass class, uint16 confidence);

    SaleVault public immutable vault;
    address public immutable router;
    mapping(uint256 orderId => bool exists) public requested;
    mapping(uint256 orderId => Decision decision) public decisions;

    constructor(SaleVault vault_, address router_) {
        if (address(vault_).code.length == 0 || router_ == address(0) || router_ == vault_.merchant()) {
            revert InvalidSetup();
        }
        vault = vault_;
        router = router_;
    }

    function request(uint256 orderId, string calldata text) external {
        (address buyer, bool open) = vault.supportOpen(orderId);
        if (msg.sender != buyer) revert NotBuyer();
        if (!open) revert OrderUnavailable();
        if (requested[orderId]) revert RequestExists();

        bytes calldata input = bytes(text);
        if (input.length == 0 || input.length > MAX_TEXT_BYTES) revert InvalidText();
        bool hasLetter = false;
        for (uint256 i; i < input.length; ++i) {
            uint8 char = uint8(input[i]);
            if (char < 32 || char > 126) revert InvalidText();
            if ((char >= 65 && char <= 90) || (char >= 97 && char <= 122)) hasLetter = true;
        }
        if (!hasLetter) revert InvalidText();

        requested[orderId] = true;
        emit Request(orderId, text);
    }

    function route(uint256 orderId, RouteClass class, uint16 confidence) external {
        if (msg.sender != router) revert NotRouter();
        if (confidence > RoutePolicy.MAX_CONFIDENCE) revert InvalidConfidence();
        if (!requested[orderId]) revert NoRequest();
        if (decisions[orderId].routed) revert AlreadyRouted();
        (, bool open) = vault.supportOpen(orderId);
        if (!open) revert OrderUnavailable();

        // Base Sepolia timestamps fit in uint64.
        // forge-lint: disable-next-line(unsafe-typecast)
        decisions[orderId] = Decision(true, class, confidence, uint64(block.timestamp));
        emit Routed(orderId, class, confidence);
    }
}
