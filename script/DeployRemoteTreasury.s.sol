// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexCustodianFees } from "../src/index/periphery/IndexCustodianFees.sol";
import { HookAuthority } from "../src/HookAuthority.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { ITreasuryPools } from "../src/treasury/TreasuryPoolsRoutes.sol";

/// @notice Deploys the shared index pools and their remote treasury on a chain without SZR
/// (`docs/specs/remote-treasury.md`, ported to `IndexPools` per `DeployPoolsTreasury`). The
/// pools' `protocol` never changes, so it is the treasury's address, predicted from the
/// broadcaster's live nonce: `IndexPoolsAux`, `IndexCustodianFees`, `IndexPools`, `setPools`,
/// then `RemoteTreasury` at the fifth nonce. A wrong prediction reverts the run in simulation.
/// @dev Its variables start with `REMOTE_` because forge loads `.env` into every script and the
/// plain names mean Robinhood Chain's. `REMOTE_METRIC_FACTORY` may be left unset: Metric hops
/// then revert. `REMOTE_INDEX_CUSTODIANS` (comma separated, up to four) are the share holders
/// whose shares carry no fees; unset, it is `REMOTE_POOL_MANAGER` alone. A list given must
/// include `REMOTE_POOL_MANAGER`, the treasury's own v4 venue. `REMOTE_POOL_MANAGER` and
/// `REMOTE_WETH` must be the authority's own `poolManager` and `backingAsset`.
/// Set the deployed treasury as the arbitrage hook's `TREASURY`.
///
/// Broadcast procedure (the prediction holds only if the five transactions are the
/// broadcaster's next five):
/// 1. Use a dedicated, fresh key for this run and nothing else.
/// 2. Run with `--slow`, so each transaction is mined before the next is sent.
/// 3. If the run stops part way, recover only with `--resume`; never re-run from the start.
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
    error MissingPoolManagerCustodian();
    error WrongPoolManager();
    error WrongWeth();

    function run()
        external
        returns (RemoteTreasury treasury, IndexPools pools, IndexCustodianFees fees)
    {
        return run(
            vm.envUint("EXPECTED_CHAIN_ID"),
            ISzrLiquidity(vm.envAddress("REMOTE_AUTHORITY")),
            IPoolManager(vm.envAddress("REMOTE_POOL_MANAGER")),
            vm.envAddress("REMOTE_WETH"),
            IMetricFactory(vm.envOr("REMOTE_METRIC_FACTORY", address(0))),
            vm.envAddress("REMOTE_HOME_TREASURY"),
            vm.envOr("REMOTE_INDEX_CUSTODIANS", ",", new address[](0))
        );
    }

    /// @notice Typed inputs let rehearsals execute without shared environment-variable state.
    function run(
        uint256 chainId,
        ISzrLiquidity authority,
        IPoolManager poolManager,
        address weth,
        IMetricFactory metricFactory,
        address homeTreasury,
        address[] memory custodians
    ) public returns (RemoteTreasury treasury, IndexPools pools, IndexCustodianFees fees) {
        _validate(chainId, authority, poolManager, weth, homeTreasury);
        custodians = _custodians(poolManager, custodians);
        vm.startBroadcast();
        address predicted = _predict();
        (pools, fees) = _deployPools(authority, predicted, custodians);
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
        console2.log("INDEX_CUSTODIAN_FEES", address(fees));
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

    /// Unset, the pool manager alone; given, it must be in the list.
    function _custodians(IPoolManager poolManager, address[] memory custodians)
        internal
        pure
        returns (address[] memory)
    {
        address pm = address(poolManager);
        if (custodians.length == 0) {
            custodians = new address[](1);
            custodians[0] = pm;
            return custodians;
        }
        for (uint256 index; index < custodians.length; index++) {
            if (custodians[index] == pm) return custodians;
        }
        revert MissingPoolManagerCustodian();
    }

    /// The treasury's address: four transactions (three creations and `setPools`) come
    /// before it, from the broadcaster's nonce as the chain has it now.
    function _predict() internal returns (address) {
        (, address deployer,) = vm.readCallers();
        return vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 4);
    }

    function _deployPools(
        ISzrLiquidity authority,
        address predicted,
        address[] memory custodians
    ) internal returns (IndexPools pools, IndexCustodianFees fees) {
        IndexPoolsAux aux = new IndexPoolsAux(authority, predicted, custodians);
        fees = new IndexCustodianFees();
        address[] memory collectors = new address[](custodians.length);
        for (uint256 index; index < custodians.length; index++) {
            collectors[index] = address(fees);
        }
        pools = new IndexPools(authority, predicted, aux, custodians, collectors);
        fees.setPools(address(pools));
    }
}
