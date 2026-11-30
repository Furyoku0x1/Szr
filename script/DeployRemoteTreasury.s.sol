// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";

/// @notice Deploys the remote treasury on a chain without SZR (docs/specs/remote-treasury.md).
/// It makes that chain's index pool factory itself. Its variables start with `REMOTE_` because
/// forge loads `.env` into every script and the plain names mean Robinhood Chain's.
/// `REMOTE_METRIC_FACTORY` may be left unset: Metric hops then revert.
contract DeployRemoteTreasury is Script {
    uint256 internal constant HOME_CHAIN_ID = 4663;

    error WrongChain();
    error HomeChain();
    error MissingAuthority();
    error MissingPoolManager();
    error MissingWeth();
    error MissingHomeTreasury();
    error WrongFactory();

    function run() external returns (RemoteTreasury treasury) {
        return run(
            vm.envUint("EXPECTED_CHAIN_ID"),
            ISzrLiquidity(vm.envAddress("REMOTE_AUTHORITY")),
            IPoolManager(vm.envAddress("REMOTE_POOL_MANAGER")),
            vm.envAddress("REMOTE_WETH"),
            IMetricFactory(vm.envOr("REMOTE_METRIC_FACTORY", address(0))),
            vm.envAddress("REMOTE_HOME_TREASURY")
        );
    }

    /// @notice Typed inputs let rehearsals execute without shared environment-variable state.
    function run(
        uint256 chainId,
        ISzrLiquidity authority,
        IPoolManager poolManager,
        address weth,
        IMetricFactory metricFactory,
        address homeTreasury
    ) public returns (RemoteTreasury treasury) {
        if (block.chainid != chainId) revert WrongChain();
        // Robinhood Chain has SZR and its own treasury.
        if (block.chainid == HOME_CHAIN_ID) revert HomeChain();
        if (address(authority).code.length == 0) revert MissingAuthority();
        if (address(poolManager).code.length == 0) revert MissingPoolManager();
        if (weth.code.length == 0) revert MissingWeth();
        if (homeTreasury == address(0)) revert MissingHomeTreasury();
        vm.broadcast();
        treasury = new RemoteTreasury(
            authority, poolManager, weth, metricFactory, homeTreasury, HOME_CHAIN_ID
        );
        if (treasury.indexFactory().protocol() != address(treasury)) revert WrongFactory();
        console2.log("REMOTE_TREASURY", address(treasury));
        // Pass this to the index scripts and set it as the hook's TREASURY.
        console2.log("INDEX_POOL_FACTORY", address(treasury.indexFactory()));
    }
}
