// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {IOrderDecisions, SaleVault} from "../src/SaleVault.sol";
import {RequestDesk} from "../src/RequestDesk.sol";
import {DeskReactive} from "../src/DeskReactive.sol";

abstract contract TestnetDeployment is Script {
    error WrongChain(uint256 expected, uint256 actual);
    error MissingContract(address expected);
    error UnexpectedReactVmContext();

    function _requireChain(string memory config, string memory path) internal view {
        uint256 expected = vm.parseJsonUint(config, path);
        if (block.chainid != expected) revert WrongChain(expected, block.chainid);
    }
}

contract DeployBase is TestnetDeployment {
    function run() external returns (SaleVault vault, RequestDesk desk) {
        string memory config = vm.readFile("config/chains.json");
        _requireChain(config, ".destinations.baseSepolia.chainId");
        address proxy = vm.parseJsonAddress(config, ".destinations.baseSepolia.callbackProxy");
        if (proxy.code.length == 0) revert MissingContract(proxy);

        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address router = vm.envAddress("ROUTER_ADDRESS");
        vm.startBroadcast(key);
        vault = new SaleVault{value: vm.envOr("VAULT_TOPUP", uint256(0))}(proxy);
        desk = new RequestDesk(vault, router);
        vault.setDesk(IOrderDecisions(address(desk)));
        vm.stopBroadcast();
    }
}

contract DeployLasna is TestnetDeployment {
    function run() external returns (DeskReactive reactive) {
        string memory config = vm.readFile("config/chains.json");
        _requireChain(config, ".reactive.chainId");
        address system = vm.parseJsonAddress(config, ".reactive.reactiveLibSystemContract");
        if (system.code.length == 0) revert MissingContract(system);

        uint256 key = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address desk = vm.envAddress("DESK_ADDRESS");
        address vault = vm.envAddress("VAULT_ADDRESS");
        vm.startBroadcast(key);
        reactive = new DeskReactive{value: vm.envOr("REACTIVE_TOPUP", uint256(0))}(desk, vault);
        vm.stopBroadcast();
        if (reactive.isReactVm()) revert UnexpectedReactVmContext();
    }
}
