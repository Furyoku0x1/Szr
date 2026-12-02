// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { VmSafe } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev Survivors of the mutation pass of `docs/specs/index-test-gaps.md` in today's
/// largest-first tries (a candidate with a first size), the floor and the set-aside events.
contract IndexBalancerGapsTriesTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;
    PoolKey internal venue;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        venue = _venue(token, unit, 1.05e18, DEEP, 3000);
        _attach(pool, unit, token, venue, 1e15, 0);
    }

    /// With a first size and every try failing at its last step, the donation, the five
    /// sizes are tried and no more: the first, the whole gap, a half, a quarter, an eighth.
    function testAFirstSizeGetsFiveTriesAndNoMore() public {
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
        (,, uint256 first,) = balancer.planned(address(pool), token, unit);
        assertGt(first, 0, "a first size");
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 5
        );
        assertEq(balancer.balance(address(pool), token, unit), 0, "every try failed");
    }

    /// Tries failing at the donation on hook gas from 1M to 2M: once the budget left is
    /// under `ATTEMPT_GAS` no try is made, so the count of tries steps up with the gas.
    /// Measured on the fallback-size build; re-measured when `END_GAS` rose from 40,000 to
    /// 150,000, which moved each step up (old to new at 1.0M to 2.0M: 2,2,2,3,3,3,3,4,4,4,4
    /// to 2,2,2,2,3,3,3,3,3,4,4).
    function testNoTryOnABudgetUnderAnAttempt() public {
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
        uint8[11] memory expected =
            amsterdam ? [0, 0, 0, 0, 0, 0, 3, 3, 3, 3, 3] : [2, 2, 2, 2, 3, 3, 3, 3, 3, 4, 4];
        for (uint256 step; step < expected.length; step++) {
            // Under Amsterdam's rules a try costs three times as much, so the steps lie lower:
            // 0.5M to 0.9M, where no try is made below 0.74M and three from it.
            uint256 gas = amsterdam ? 500_000 + step * 40_000 : 1_000_000 + step * 100_000;
            uint256 snapshot = vm.snapshotState();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.beforeSwap{ gas: gas }(address(this), token, unit);
            uint256 count = _attempts();
            console.log("hook gas, attempts", gas, count);
            assertEq(count, expected[step], "tries for the gas");
            vm.revertToState(snapshot);
        }
    }

    /// The same for rising tries, the walk switched off: no try on a budget under
    /// `ATTEMPT_GAS`. Measured on the fallback-size build; old to new with `END_GAS` at
    /// 150,000: 1,1,2,3,3,3,3,4,4,4,4 to 1,1,1,2,3,3,3,3,4,4,4.
    function testNoRisingTryOnABudgetUnderAnAttempt() public {
        vm.mockCallRevert(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), ""
        );
        vm.mockCallRevert(
            address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
        );
        uint8[11] memory expected =
            amsterdam ? [0, 0, 0, 0, 0, 0, 3, 3, 3, 3, 3] : [1, 1, 1, 2, 3, 3, 3, 3, 4, 4, 4];
        for (uint256 step; step < expected.length; step++) {
            // Under Amsterdam's rules a try costs three times as much, so the steps lie lower:
            // 0.5M to 0.9M, where no try is made below 0.74M and three from it.
            uint256 gas = amsterdam ? 500_000 + step * 40_000 : 1_000_000 + step * 100_000;
            uint256 snapshot = vm.snapshotState();
            vm.startStateDiffRecording();
            vm.prank(address(pool));
            balancer.beforeSwap{ gas: gas }(address(this), token, unit);
            uint256 count = _attempts();
            console.log("hook gas, rising attempts", gas, count);
            assertEq(count, expected[step], "rising tries for the gas");
            vm.revertToState(snapshot);
        }
    }

    /// The calls the balancer made to its own `attempt` since recording began.
    function _attempts() internal returns (uint256 count) {
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 index; index < accesses.length; index++) {
            VmSafe.AccountAccess memory access = accesses[index];
            if (access.kind != VmSafe.AccountAccessKind.Call) continue;
            if (access.account != address(balancer)) continue;
            if (access.data.length < 4) continue;
            if (bytes4(access.data) == IndexBalancer.attempt.selector) count++;
        }
    }

    /// A gap exactly at the floor, the pool's minimum gap, is tried.
    function testAGapAtTheFloorIsTried() public {
        (, uint256 width,,) = balancer.planned(address(pool), token, unit);
        settings.setLimits(address(pool), width, 0);
        _apply(pool, token);
        (uint128 gap,) = settings.limitsOf(address(pool));
        assertEq(gap, width, "the floor is the gap");
        assertGt(balancer.balance(address(pool), token, unit), 0, "tried");
    }

    /// A candidate whose tries all fail in a swap is set aside, and the balancer says so.
    function testACandidateSetAsideIsAnnounced() public {
        (Cycle memory cycle, uint256 width,,) = balancer.planned(address(pool), token, unit);
        // Every try fails certain: the index pool returns too little, so the size loses
        // after its legs returned. A token's fee on transfer is not seen by the balancer
        // and sets nothing aside (`docs/specs/index-balancer-amsterdam.md`, Tier C).
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IndexPool.swap.selector),
            abi.encode(uint256(1), uint256(1))
        );
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancer.SetAside(address(pool), cycle.pay, cycle.take, width);
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: HOOK_GAS }(address(this), unit, token);
    }

    /// A pair whose Metric venues all refused is set aside, and the balancer says so with
    /// no venues named and the gap of its first refusal.
    function testAPairSetAsideIsAnnounced() public {
        address[] memory list = _two(18, 18);
        IndexPool refusing =
            _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        for (uint256 index; index < 3; index++) {
            MockBinPool bin = _metricVenue(list[0], list[1], 1.05e18, 2000e18, true);
            bin.setSwitches(0, false, true, false);
            (routes[index].metric, routes[index].pool) = (true, address(bin));
        }
        _attachRoutes(refusing, list[1], list[0], routes, 1e15, 0);
        (, uint256 width,,) = balancer.planned(address(refusing), list[0], list[1]);
        IndexToken(list[1]).approve(address(refusing), type(uint256).max);
        // Under 7M of hook gas the later rounds' refusals are tried on less than a full try's
        // gas (`FULL_TRY_GAS` is 2.6M), so are not quick and the pair is not set aside for
        // want of any venue: no pair-level announcement, only candidates if any. A cost of
        // the rule.
        if (FULL_HOOK_GAS < 7_000_000) {
            vm.recordLogs();
            _swap(refusing, list[1], list[0], 1e18, true);
            VmSafe.Log[] memory logs = vm.getRecordedLogs();
            for (uint256 index; index < logs.length; index++) {
                if (logs[index].emitter != address(balancer)) continue;
                if (logs[index].topics[0] != IndexBalancer.SetAside.selector) continue;
                assertTrue(logs[index].topics[2] != bytes32(0), "a candidate, not the pair");
            }
            return;
        }
        vm.expectEmit(true, true, true, true, address(balancer));
        emit IndexBalancer.SetAside(address(refusing), address(0), address(0), width);
        _swap(refusing, list[1], list[0], 1e18, true);
    }
}
