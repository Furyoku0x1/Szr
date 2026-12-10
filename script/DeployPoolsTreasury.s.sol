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
import { IndexCustodianFees } from "../src/index/periphery/IndexCustodianFees.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools } from "../src/treasury/TreasuryPoolsRoutes.sol";

/// @notice Deploys the shared index pools and their treasury
/// (`docs/specs/index-pools-integrators.md`, (b) update item 6). The pools' `protocol` never
/// changes, so it is the treasury's address, predicted from the broadcaster's live nonce:
/// `IndexPoolsAux`, `IndexCustodianFees`, `IndexPools`, `setPools`, then `SzrPoolsTreasury`
/// at the fifth nonce. A wrong prediction reverts the run in simulation.
/// @dev `CORE` is the Core the treasury donates to and `METRIC_FACTORY` is Metric's pool
/// factory, as in `DeploySzrTreasury`. `INDEX_CUSTODIANS` (comma separated, up to four) are
/// the share holders whose shares carry no fees; unset, it is Liquidity's pool manager
/// alone. Each custodian's collector is the `IndexCustodianFees` deployed here. The
/// broadcaster deploys `IndexCustodianFees` and so is the one that may call its `setPools`,
/// which this script does; it has no other role. A list given must include Liquidity's pool
/// manager, the treasury's own v4 venue.
///
/// Broadcast procedure (the prediction holds only if the five transactions are the
/// broadcaster's next five):
/// 1. Use a dedicated, fresh key for this run and nothing else.
/// 2. Run with `--slow`, so each transaction is mined before the next is sent.
/// 3. If the run stops part way, recover only with `--resume`; never re-run from the start.
/// 4. Send nothing else from the key while the run is in progress.
/// 5. Before creating any pool, check on-chain that `pools.protocol()` has code and equals
///    the deployed `SzrPoolsTreasury`.
contract DeployPoolsTreasury is Script {
    error MissingCore();
    error MissingLiquidity();
    error MissingMetricFactory();
    error WrongPrediction();
    error WrongTokens();
    error MissingPoolManagerCustodian();

    function run()
        external
        returns (SzrPoolsTreasury treasury, IndexPools pools, IndexCustodianFees fees)
    {
        return run(
            SzrCore(vm.envAddress("CORE")),
            IMetricFactory(vm.envAddress("METRIC_FACTORY")),
            vm.envOr("INDEX_CUSTODIANS", ",", new address[](0))
        );
    }

    /// @notice Typed inputs let rehearsals run without shared environment-variable state.
    function run(SzrCore core, IMetricFactory metricFactory, address[] memory custodians)
        public
        returns (SzrPoolsTreasury treasury, IndexPools pools, IndexCustodianFees fees)
    {
        if (address(core).code.length == 0) revert MissingCore();
        if (address(metricFactory).code.length == 0) revert MissingMetricFactory();
        Liquidity liquidity = Liquidity(core.liquidity());
        // Without Liquidity there is no manager to run the treasury or approve hooks.
        if (address(liquidity).code.length == 0) revert MissingLiquidity();
        if (liquidity.manager() == address(0)) revert MissingLiquidity();
        custodians = _custodians(liquidity, custodians);
        vm.startBroadcast();
        address predicted = _predict();
        (pools, fees) = _deployPools(liquidity, predicted, custodians);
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
        console2.log("INDEX_CUSTODIAN_FEES", address(fees));
        console2.logBytes32(address(treasury).codehash);
    }

    /// Unset, the pool manager alone; given, it must be in the list.
    function _custodians(Liquidity liquidity, address[] memory custodians)
        internal
        view
        returns (address[] memory)
    {
        address poolManager = address(liquidity.poolManager());
        if (custodians.length == 0) {
            custodians = new address[](1);
            custodians[0] = poolManager;
            return custodians;
        }
        for (uint256 index; index < custodians.length; index++) {
            if (custodians[index] == poolManager) return custodians;
        }
        revert MissingPoolManagerCustodian();
    }

    /// The treasury's address: four transactions (three creations and `setPools`) come
    /// before it, from the broadcaster's nonce as the chain has it now.
    function _predict() internal returns (address) {
        (, address deployer,) = vm.readCallers();
        return vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 4);
    }

    function _deployPools(Liquidity liquidity, address predicted, address[] memory custodians)
        internal
        returns (IndexPools pools, IndexCustodianFees fees)
    {
        ISzrLiquidity authority = ISzrLiquidity(address(liquidity));
        IndexPoolsAux aux = new IndexPoolsAux(authority, predicted, custodians);
        fees = new IndexCustodianFees();
        address[] memory collectors = new address[](custodians.length);
        for (uint256 index; index < collectors.length; index++) {
            collectors[index] = address(fees);
        }
        pools = new IndexPools(authority, predicted, aux, custodians, collectors);
        fees.setPools(address(pools));
    }
}
