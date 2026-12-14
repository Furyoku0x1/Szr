// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { FixedVenueAdapter } from "../src/index/venues/FixedVenueAdapter.sol";
import { HookAuthority } from "../src/HookAuthority.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { ITreasuryPools } from "../src/treasury/TreasuryPoolsRoutes.sol";

/// @notice Deploys the shared index pools and their remote treasury on a chain without SZR
/// (`docs/specs/remote-treasury.md`, ported to `IndexPools` per `DeployPoolsTreasury`). The
/// pools' `protocol` never changes, so it is the treasury's address, predicted from the
/// broadcaster's live nonce: `FixedVenueAdapter`, `IndexPoolsAux`, `IndexPools`, then
/// `RemoteTreasury` at the fourth nonce. A wrong prediction reverts the run in simulation.
/// @dev Its variables start with `REMOTE_` because forge loads `.env` into every script and the
/// plain names mean Robinhood Chain's. `REMOTE_METRIC_FACTORY` may be left unset: Metric hops
/// then revert.
/// The pool manager is the treasury's own v4 venue: a `FixedVenueAdapter` for it is deployed
/// and passed to the pools as their initial adapter and venue (it counts from the block
/// after deployment). Other adapters are approved later (`setAdapter`) and their venues
/// registered. `REMOTE_POOL_MANAGER` and `REMOTE_WETH` must be the
/// authority's own `poolManager` and `backingAsset`.
/// Set the deployed treasury as the arbitrage hook's `TREASURY`.
///
/// Broadcast procedure (the prediction holds only if the four creations are the
/// broadcaster's next four transactions):
/// 1. Use a dedicated, fresh key for this run and nothing else.
/// 2. Run with `--slow`, so each transaction is mined before the next is sent.
/// 3. If a creation fails or the run stops part way, resume with `--resume`; never restart
///    from the start.
/// 4. Send nothing else from the key while the run is in progress.
/// 5. Before creating any pool, check on-chain that `pools.protocol()` has code and equals
///    the deployed `RemoteTreasury`.
contract DeployRemoteTreasury is Script {
    uint256 internal constant HOME_CHAIN_ID = 4663;

    error WrongChain();
    error HomeChain();
    error MissingAuthority();
    error MissingPoolManager();
    error MissingWeth();
    error MissingHomeTreasury();
    error WrongPrediction();
    error WrongPoolManager();
    error WrongWeth();

    function run() external returns (RemoteTreasury treasury, IndexPools pools) {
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
    ) public returns (RemoteTreasury treasury, IndexPools pools) {
        _validate(chainId, authority, poolManager, weth, homeTreasury);
        vm.startBroadcast();
        address predicted = _predict();
        pools = _deployPools(authority, predicted, address(poolManager));
        treasury = new RemoteTreasury(
            authority,
            poolManager,
            weth,
            metricFactory,
            ITreasuryPools(address(pools)),
            homeTreasury,
            HOME_CHAIN_ID
        );
        vm.stopBroadcast();
        if (address(treasury) != predicted) revert WrongPrediction();
        if (pools.protocol() != address(treasury)) revert WrongPrediction();
        if (pools.protocol().code.length == 0) revert WrongPrediction();
        // Set this as the arbitrage hook's TREASURY.
        console2.log("REMOTE_TREASURY", address(treasury));
        console2.log("INDEX_POOLS", address(pools));
        console2.log("INDEX_POOLS_AUX", pools.aux());
        console2.logBytes32(address(treasury).codehash);
    }

    function _validate(
        uint256 chainId,
        ISzrLiquidity authority,
        IPoolManager poolManager,
        address weth,
        address homeTreasury
    ) internal view {
        if (block.chainid != chainId) revert WrongChain();
        // Robinhood Chain has SZR and its own treasury.
        if (block.chainid == HOME_CHAIN_ID) revert HomeChain();
        if (address(authority).code.length == 0) revert MissingAuthority();
        if (authority.manager() == address(0)) revert MissingAuthority();
        if (address(poolManager).code.length == 0) revert MissingPoolManager();
        if (weth.code.length == 0) revert MissingWeth();
        if (homeTreasury == address(0)) revert MissingHomeTreasury();
        // The treasury must trade at the same pool manager and in the same WETH as the hook
        // its authority runs.
        HookAuthority hookAuthority = HookAuthority(address(authority));
        if (hookAuthority.poolManager() != address(poolManager)) revert WrongPoolManager();
        if (hookAuthority.backingAsset() != weth) revert WrongWeth();
    }

    /// The treasury's address: three creations come
    /// before it, from the broadcaster's nonce as the chain has it now.
    function _predict() internal returns (address) {
        (, address deployer,) = vm.readCallers();
        return vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 3);
    }

    function _deployPools(ISzrLiquidity authority, address predicted, address poolManager)
        internal
        returns (IndexPools pools)
    {
        address[] memory venues = new address[](1);
        venues[0] = poolManager;
        FixedVenueAdapter adapter = new FixedVenueAdapter(venues);
        IndexPoolsAux aux = new IndexPoolsAux(authority, predicted);
        pools = new IndexPools(authority, predicted, aux, address(adapter), venues);
    }
}
