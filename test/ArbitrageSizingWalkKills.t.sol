// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageSizingWalkTest } from "./ArbitrageSizingWalk.t.sol";
import { V4Read } from "../src/arbitrage/lib/V4Read.sol";
import { SizingWalk } from "../src/arbitrage/lib/SizingWalk.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev Mutation kills (docs/specs/hook-mutation-kills.md, Group 1: S20, S29, S30).
contract ArbitrageSizingWalkKillsTest is ArbitrageSizingWalkTest {
    function _two() internal returns (PoolKey[] memory path) {
        path = new PoolKey[](2);
        path[0] = _pool(3000, 60, uint160(Q96 * 11 / 10), UNITS);
        path[1] = _pool(3001, 60, uint160(Q96 * 101 / 100), UNITS);
    }

    function _bothLegs(PoolKey[] memory path) internal view returns (SizingWalk.Leg[] memory) {
        return _legs(
            walker.plainLeg(_id(path[0]), true, 60, 1e18),
            walker.plainLeg(_id(path[1]), false, 60, 1e18)
        );
    }

    /// S20: dust at every range of the dear pool keeps the walk crossing ticks until it hits
    /// its step cap, which must be reported as the walk stopping short.
    function testWalkThatHitsItsStepCapIsShort() public {
        PoolKey[] memory path = _two();
        for (int24 tick = 600; tick < 1920; tick += 60) {
            _position(path[0], tick, tick + 60, UNITS / 100);
        }
        (SizingWalk.Walk memory found,) = walker.walk(_bothLegs(path), 0);
        assertEq(found.steps, SizingWalk.SIZING_STEPS, "every step is used");
        assertTrue(found.short, "the cap is reported as short");
    }

    /// S29 and S30: a protocol fee in each leg's own direction changes what the real swaps
    /// return, and the walk's prediction must follow it.
    function testWalkPredictsTheProtocolFeeInEachDirection() public {
        PoolKey[] memory path = _two();
        manager.setProtocolFeeController(address(this));
        manager.setProtocolFee(path[0], 1000);
        manager.setProtocolFee(path[1], uint24(1000) << 12);
        address[] memory inputs = new address[](2);
        inputs[0] = token0;
        inputs[1] = token1;
        (SizingWalk.Walk memory found,) = walker.walk(_bothLegs(path), 0);
        assertGt(found.total, 0, "the walk finds a size");
        int256 real = int256(quoter.quote(path, inputs, found.total)) - int256(found.total);
        assertApproxEqAbs(real, found.predicted, 8 * (found.steps + 1), "predicted profit");
    }

    /// S05 and S46: legs whose rates multiply past the walk's cap cannot be composed, so the
    /// walk stops where it is and says it is short, rather than sizing on an overflow.
    function testComposeBeyondTheRateCapIsShort() public view {
        SizingWalk.Leg[] memory legs = new SizingWalk.Leg[](2);
        legs[0] = walker.fixedLeg(1 << 140);
        legs[1] = walker.fixedLeg(1 << 140);
        (bool more, SizingWalk.Walk memory found) = walker.round(legs, 0);
        assertFalse(more, "over");
        assertTrue(found.short, "short");
        assertTrue(found.stopped, "stopped");
        assertEq(found.total, 0, "nothing found");
    }

    /// V17 and V18: the limit stays inside the range the pool manager accepts at either end.
    function testLimitStaysInsideTheTickRange() public view {
        assertEq(
            V4Read._limitFrom(TickMath.MIN_SQRT_PRICE, true, 0),
            TickMath.MIN_SQRT_PRICE + 1,
            "the low end"
        );
        assertEq(
            V4Read._limitFrom(TickMath.MAX_SQRT_PRICE, false, 0),
            TickMath.MAX_SQRT_PRICE - 1,
            "the high end"
        );
    }
}
