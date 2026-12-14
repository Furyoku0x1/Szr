// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import { Liquidity } from "../src/Liquidity.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { FixedVenueAdapter } from "../src/index/venues/FixedVenueAdapter.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools } from "../src/treasury/TreasuryPoolsRoutes.sol";

/// @notice Deploys the shared index pools and their treasury
/// (`docs/specs/index-pools-integrators.md`, (b) update item 6). The pools' `protocol` never
/// changes, so it is the treasury's address, predicted from the broadcaster's live nonce:
/// `FixedVenueAdapter`, `IndexPoolsAux`, `IndexPools`, then `SzrPoolsTreasury` at the fourth
/// nonce. A wrong prediction reverts the run in simulation.
/// @dev `CORE` is the Core the treasury donates to and `METRIC_FACTORY` is Metric's pool
/// factory, as in `DeploySzrTreasury`. The pool manager is the treasury's own v4 venue, so a
/// `FixedVenueAdapter` for it is deployed and passed to the pools as their initial adapter and
/// venue (it counts from the block after deployment, before any pool exists). Other adapters
/// are approved later (`setAdapter`) and their venues registered (`registerVenue`).
///
/// Broadcast procedure (the prediction holds only if the four creations are the
/// broadcaster's next four transactions):
/// 1. Use a dedicated, fresh key for this run and nothing else.
/// 2. Run with `--slow`, so each transaction is mined before the next is sent.
/// 3. If a creation fails or the run stops part way, resume with `--resume`; never restart
///    from the start.
/// 4. Send nothing else from the key while the run is in progress.
/// 5. Before creating any pool, check on-chain that `pools.protocol()` has code and equals
///    the deployed `SzrPoolsTreasury`.
contract DeployPoolsTreasury is Script {
    error MissingCore();
    error MissingLiquidity();
    error MissingMetricFactory();
    error WrongPrediction();
    error WrongTokens();
    error MissingPoolManager();

    function run() external returns (SzrPoolsTreasury treasury, IndexPools pools) {
        return
            run(SzrCore(vm.envAddress("CORE")), IMetricFactory(vm.envAddress("METRIC_FACTORY")));
    }

    /// @notice Typed inputs let rehearsals run without shared environment-variable state.
    function run(SzrCore core, IMetricFactory metricFactory)
        public
        returns (SzrPoolsTreasury treasury, IndexPools pools)
    {
        if (address(core).code.length == 0) revert MissingCore();
        if (address(metricFactory).code.length == 0) revert MissingMetricFactory();
        Liquidity liquidity = Liquidity(core.liquidity());
        // Without Liquidity there is no manager to run the treasury or approve hooks.
        if (address(liquidity).code.length == 0) revert MissingLiquidity();
        if (liquidity.manager() == address(0)) revert MissingLiquidity();
        address poolManager = address(liquidity.poolManager());
        if (poolManager.code.length == 0) revert MissingPoolManager();
        vm.startBroadcast();
        address predicted = _predict();
        pools = _deployPools(liquidity, predicted, poolManager);
        treasury = new SzrPoolsTreasury(
            core, liquidity.poolManager(), metricFactory, ITreasuryPools(address(pools))
        );
        vm.stopBroadcast();
        if (address(treasury) != predicted) revert WrongPrediction();
        if (pools.protocol() != address(treasury)) revert WrongPrediction();
        // Only adds safety in simulation: a cut must never go to an address without code.
        if (pools.protocol().code.length == 0) revert WrongPrediction();
        if (treasury.szr() != address(core.token())) revert WrongTokens();
        if (treasury.weth() != core.backingAsset()) revert WrongTokens();
        console2.log("SZR_POOLS_TREASURY", address(treasury));
        console2.log("INDEX_POOLS", address(pools));
        console2.log("INDEX_POOLS_AUX", pools.aux());
        console2.logBytes32(address(treasury).codehash);
    }

    /// The treasury's address: three creations come
    /// before it, from the broadcaster's nonce as the chain has it now.
    function _predict() internal returns (address) {
        (, address deployer,) = vm.readCallers();
        return vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 3);
    }

    function _deployPools(Liquidity liquidity, address predicted, address poolManager)
        internal
        returns (IndexPools pools)
    {
        ISzrLiquidity authority = ISzrLiquidity(address(liquidity));
        address[] memory venues = new address[](1);
        venues[0] = poolManager;
        FixedVenueAdapter adapter = new FixedVenueAdapter(venues);
        IndexPoolsAux aux = new IndexPoolsAux(authority, predicted);
        pools = new IndexPools(authority, predicted, aux, address(adapter), venues);
    }
}
