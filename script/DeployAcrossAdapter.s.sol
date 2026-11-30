// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { AcrossAdapter } from "../src/treasury/AcrossAdapter.sol";

/// @notice Deploys the Across adapter for a chain's SpokePool. The manager then registers it
/// on the remote treasury with `setAdapter`.
contract DeployAcrossAdapter is Script {
    error MissingSpokePool();

    function run() external returns (AcrossAdapter adapter) {
        return run(vm.envAddress("REMOTE_SPOKE_POOL"));
    }

    function run(address spokePool) public returns (AcrossAdapter adapter) {
        if (spokePool.code.length == 0) revert MissingSpokePool();
        vm.broadcast();
        adapter = new AcrossAdapter(spokePool);
        console2.log("ACROSS_ADAPTER", address(adapter));
    }
}
