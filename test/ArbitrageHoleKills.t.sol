// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageHoleAheadTest } from "./ArbitrageHoleAhead.t.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";

/// @dev Mutation kills (docs/specs/hook-mutation-kills.md, Group 3), on the stand-in world.
contract ArbitrageHoleKillsTest is ArbitrageHoleAheadTest {
    /// T06: a stand-in's bench holds until its `until` and not a second longer. One second
    /// before it the stand-in is not offered; at exactly `until` it is, and fails again.
    function testAStandInIsOfferedAgainAtExactlyItsBenchTime() public {
        _emptyWorld();
        uint256 start = vm.snapshotState();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 60));
        bool buying = _bench(_id(mainPool), true) != 0;
        uint256 until = uint64(_bench(_id(mainPool), buying));
        assertGt(until, block.timestamp, "benched");
        vm.warp(until - 1);
        vm.recordLogs();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 120));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 0, "not offered while benched");
        vm.revertToState(start);
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 60));
        vm.warp(until);
        vm.recordLogs();
        _swapTo(false, -1e9, TickMath.getSqrtPriceAtTick(centre + 120));
        assertEq(_count(ArbitrageLogic.CycleFailed.selector), 1, "offered at its bench time");
    }
}
