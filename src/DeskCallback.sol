// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {SaleVault} from "./SaleVault.sol";

contract DeskCallback is AbstractCallback {
    error InvalidEndpoints();
    error Unauthorized();

    SaleVault public immutable vault;

    constructor(IPayable proxy_, address reactive_, SaleVault vault_) payable AbstractCallback(proxy_, reactive_) {
        if (address(proxy_) == address(0) || reactive_ == address(0) || address(vault_).code.length == 0) {
            revert InvalidEndpoints();
        }
        vault = vault_;
    }

    function refund(address reactive_, uint256 orderId) external onlyServiceProvider onlyCallbackSender(reactive_) {
        vault.refund(orderId);
    }

    function redeliver(address reactive_, uint256 orderId) external onlyServiceProvider onlyCallbackSender(reactive_) {
        vault.redeliver(orderId);
    }

    function coverDebt() external {
        if (msg.sender != vault.merchant()) revert Unauthorized();
        _coverDebt();
    }
}
