// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { HoleWorld } from "./utils/HoleWorld.sol";
import { ArbitrageProbe } from "./utils/ArbitrageProbe.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";

/// @dev Mutation kills for the multi-book search (docs/specs/hook-mutation-kills.md, Y02 and
/// Y19), on the probe: a cycle with no try fails for certain, which no priced world does
/// without a misbehaving venue.
contract ArbitrageManyKillsTest is HoleWorld {
    /// The thin start pool of `ArbitrageHoleRankingTest`, with a plan against the main pool.
    function _thin() internal returns (PoolKey memory pool) {
        pool = _register(address(backing), 100, TickMath.getSqrtPriceAtTick(1_000));
        _provide(pool, 1e22);
        int24 floor = 960;
        provider.modifyLiquidity(
            pool, IPoolManager.ModifyLiquidityParams(floor + 60, floor + 660, 1e24, 0), ""
        );
        provider.modifyLiquidity(
            pool, IPoolManager.ModifyLiquidityParams(floor - 600, floor, 1e24, 0), ""
        );
        _untrack(usdPool);
        hook.setLimits(1, address(szr), 11_000_000, 6e19, 1.0001e18);
    }

    /// Y02: a book's cycle that fails counts as one failure of the shared rule, and the search
    /// goes on.
    function testAFailedCycleInABookIsCounted() public {
        PoolKey memory thin = _thin();
        (bool more, uint256 failures) =
            _probeInHook().tryManyFailing(_id(thin), address(backing));
        assertTrue(more, "the search goes on");
        assertEq(failures, 1, "one failure");
    }

    /// Y19: a cycle prices again every pool it traded, its second connecting pool too, in the
    /// other books that hold it as a venue.
    function testTheSecondLinkIsPricedAgainInOtherBooks() public {
        ArbitrageProbe probe = _probeInHook();
        bytes32[2] memory both = [_id(usdPool), _id(mainPool)];
        bytes32[2] memory one = [_id(usdPool), bytes32(0)];
        assertGt(
            probe.requotedAfter(_id(mainPool), bytes32(uint256(5)), both), 0, "second link"
        );
        assertEq(probe.requotedAfter(_id(mainPool), bytes32(uint256(5)), one), 0, "not traded");
    }
}
