// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;

import {Script} from "forge-std/Script.sol";
import {SaleVault} from "../src/SaleVault.sol";
import {RequestDesk} from "../src/RequestDesk.sol";

abstract contract BaseAction is Script {
    error WrongChain(uint256 expected, uint256 actual);

    function checkBase() internal view {
        uint256 expected = vm.parseJsonUint(vm.readFile("config/chains.json"), ".destinations.baseSepolia.chainId");
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }
}

contract SetPurchaseAllowance is BaseAction {
    function run() external {
        checkBase();
        SaleVault vault = SaleVault(vm.envAddress("VAULT_ADDRESS"));
        address buyer = vm.envAddress("BUYER_ADDRESS");
        uint256 remaining = vm.envUint("BUYER_PURCHASE_ALLOWANCE");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        vault.setPurchaseAllowance(buyer, remaining);
        vm.stopBroadcast();
    }
}

contract ListItem is BaseAction {
    function run() external {
        checkBase();
        SaleVault vault = SaleVault(vm.envAddress("VAULT_ADDRESS"));
        bytes32 item = vm.envBytes32("ITEM_ID");
        uint256 price = vm.envUint("ITEM_PRICE_WEI");
        require(price > 0 && price <= type(uint128).max, "Invalid price");
        vm.startBroadcast(vm.envUint("DEPLOYER_PRIVATE_KEY"));
        vault.listItem(item, uint128(price));
        vm.stopBroadcast();
    }
}

contract BuyItem is BaseAction {
    function run() external returns (uint256 orderId) {
        checkBase();
        SaleVault vault = SaleVault(vm.envAddress("VAULT_ADDRESS"));
        bytes32 item = vm.envBytes32("ITEM_ID");
        uint256 price = vault.prices(item);
        require(price != 0, "Item unavailable");
        vm.startBroadcast(vm.envUint("BUYER_PRIVATE_KEY"));
        orderId = vault.buy{value: price}(item);
        vm.stopBroadcast();
    }
}

contract SubmitRequest is BaseAction {
    function run() external {
        checkBase();
        RequestDesk desk = RequestDesk(vm.envAddress("DESK_ADDRESS"));
        uint256 orderId = vm.envUint("ORDER_ID");
        string memory text = vm.envString("REQUEST_TEXT");
        vm.startBroadcast(vm.envUint("BUYER_PRIVATE_KEY"));
        desk.request(orderId, text);
        vm.stopBroadcast();
    }
}

contract ClaimRefund is BaseAction {
    function run() external {
        checkBase();
        SaleVault vault = SaleVault(vm.envAddress("VAULT_ADDRESS"));
        uint256 key = vm.envUint("BUYER_PRIVATE_KEY");
        vm.startBroadcast(key);
        vault.claimRefund(payable(vm.addr(key)));
        vm.stopBroadcast();
    }
}
