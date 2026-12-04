// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexRouter } from "../src/index/IndexRouter.sol";

/// @notice Deploys `IndexRouter` against an existing `IndexPoolFactory` and WETH.
/// @dev `INDEX_POOL_FACTORY` is the factory whose pools the router will accept. `WETH` is the
/// wrapped native token used when a swap takes or pays ETH. The broadcaster has no special role.
contract DeployIndexRouter is Script {
    error MissingFactory();
    error MissingWeth();

    function run() external returns (IndexRouter router) {
        return run(IndexPoolFactory(vm.envAddress("INDEX_POOL_FACTORY")), vm.envAddress("WETH"));
    }

    /// @notice Typed inputs let rehearsals run without shared environment-variable state.
    function run(IndexPoolFactory factory, address weth) public returns (IndexRouter router) {
        if (address(factory).code.length == 0) revert MissingFactory();
        if (weth.code.length == 0) revert MissingWeth();
        vm.startBroadcast();
        router = new IndexRouter(factory, weth);
        vm.stopBroadcast();
        console2.log("INDEX_ROUTER", address(router));
        console2.logBytes32(address(router).codehash);
    }
}
