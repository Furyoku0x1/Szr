// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { SzrCore } from "../SzrCore.sol";
import { IMetricFactory } from "../interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../interfaces/ISzrModules.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "./TreasuryPoolsRoutes.sol";

/// @notice The address that receives the shared index pools' protocol cut. The manager can do
/// two things with what it holds: swap it to SZR and hand that to Core (`retire`), or swap it
/// to WETH, pay the team its share and add the rest to Core's backing (`back`). Only
/// Liquidity's manager may call either, and picks the route and the least it accepts. Anyone
/// may call `redeem` to turn a pool-manager claim the arbitrage hook minted here into the
/// token itself, because the treasury has no owner and could not otherwise reach it.
/// @dev No owner and no rescue. Only the manager converts, and a route must deliver the
/// minimum. `redeem`, `wrapEther`, `collectIndex` and `claimIndex` are open because they pay
/// only this contract; `exitIndex` is the manager's.
/// Venues are authenticated and each hop's output comes from a source a venue cannot fake:
/// the pool manager's delta for v4, the pool's report for Metric pools of `metricFactory`, and
/// the return of `swap` for pools of `pools`, whose `protocol` is this contract. Balances
/// only back that up (a hop spends at most its input and delivers at least its output),
/// because anyone may pay this contract mid-hop, for example through `payProtocol`. Each hop
/// settles on its own. Native ETH only exists inside a v4 hop; between hops the treasury
/// holds WETH.
/// A copy of `SzrTreasury` on `TreasuryPoolsRoutes`
/// (`docs/specs/index-pools-integrators.md`, (b) and its 2026-12-10 update).
contract SzrPoolsTreasury is TreasuryPoolsRoutes {
    SzrCore public immutable core;
    address public immutable szr;

    event Backed(address indexed tokenIn, uint256 amountIn, uint256 backed, uint256 teamFee);
    event Retired(address indexed tokenIn, uint256 amountIn, uint256 retired);

    constructor(
        SzrCore core_,
        IPoolManager poolManager_,
        IMetricFactory metricFactory_,
        ITreasuryPools pools_
    )
        TreasuryPoolsRoutes(
            poolManager_,
            _backing(core_),
            metricFactory_,
            ISzrLiquidity(core_.liquidity()),
            pools_
        )
    {
        if (address(metricFactory_) == address(0)) {
            revert ZeroAddress();
        }
        core = core_;
        szr = address(core_.token());
    }

    function _backing(SzrCore core_) private view returns (address) {
        if (address(core_) == address(0)) revert ZeroAddress();
        return core_.backingAsset();
    }

    /// @notice Liquidity's manager, read live so a new manager takes over with no change here.
    function manager() public view override returns (address) {
        return ISzrLiquidity(core.liquidity()).manager();
    }

    /// @notice Swaps `amountIn` of `tokenIn` along `route` to WETH, pays the team its share
    /// and donates the rest to Core's backing. An empty `route` means `tokenIn` is WETH.
    function back(
        address tokenIn,
        uint256 amountIn,
        Hop[] calldata route,
        uint256 minimumOut,
        uint256 deadline
    ) external nonReentrant returns (uint256 backed, uint256 teamFee) {
        _gate(deadline);
        uint256 received = _run(tokenIn, amountIn, route, weth, minimumOut);
        // The team's share is Core's own rule for fees, paid straight to the beneficiary:
        // only Core may record fees at SzrEconomics, so WETH sent there would go uncounted.
        teamFee = core.economics().liquidityTeamFee(received);
        if (teamFee != 0) {
            SafeTransferLib.safeTransfer(weth, core.economics().beneficiary(), teamFee);
        }
        backed = received - teamFee;
        SafeTransferLib.safeApprove(weth, address(core), backed);
        core.donateBacking(backed);
        SafeTransferLib.safeApprove(weth, address(core), 0);
        emit Backed(tokenIn, amountIn, backed, teamFee);
    }

    /// @notice Swaps `amountIn` of `tokenIn` along `route` to SZR and donates all of it to
    /// Core. An empty `route` means `tokenIn` is SZR. The team takes no share of this.
    function retire(
        address tokenIn,
        uint256 amountIn,
        Hop[] calldata route,
        uint256 minimumOut,
        uint256 deadline
    ) external nonReentrant returns (uint256 retired) {
        _gate(deadline);
        retired = _run(tokenIn, amountIn, route, szr, minimumOut);
        SafeTransferLib.safeApprove(szr, address(core), retired);
        core.donateSzr(retired);
        SafeTransferLib.safeApprove(szr, address(core), 0);
        emit Retired(tokenIn, amountIn, retired);
    }
}
