// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev A `MetricFailed` that names something other than the cycle's own Metric venues is a
/// try that failed like any other (`docs/specs/index-balancer-fixes.md`, 4): no refusal is
/// recorded, nothing is dropped and the pair is not planned again for it, and the candidate
/// is handled as one whose tries failed.
contract IndexBalancerForeignNameTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    /// The token cheap in the pool, on one deep v4 venue at 1.05: the cycle sells the token
    /// on the venue and pays it to the pool manager, which reads its balance of the token
    /// and passes on whatever that read reverts with.
    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
    }

    /// The pool token's balance read by the pool manager reverts `MetricFailed` with an
    /// address of its choosing: the call before a swap plans once and sets aside what an
    /// ordinary revert there sets aside. Only what the balancer itself saw sets a candidate
    /// aside (`docs/specs/index-balancer-amsterdam.md`, Tier C), and a token's own revert,
    /// named or not, is not that: neither sets anything aside, and the candidate is tried
    /// again by every swap, which costs its failed tries within the allowance.
    function testAForeignNameIsAFailedTry() public {
        bytes memory foreign =
            abi.encodeWithSelector(IndexBalancerState.MetricFailed.selector, address(0xBEEF));
        (uint64 plain, bool plainPair) = _before(abi.encodeWithSignature("Error(string)", "no"));
        (uint64 named, bool namedPair) = _before(foreign);
        assertEq(plain, 0, "an ordinary failure of a token sets nothing aside");
        assertEq(named, plain, "nor does the foreign name");
        assertFalse(plainPair, "not the pair");
        assertFalse(namedPair, "not the pair for the name");
    }

    /// One call before a swap with the token's balance read reverting with `reason`, which
    /// must plan the pair once; the candidate's and the pair's set-aside after it, undone.
    function _before(bytes memory reason) internal returns (uint64 until, bool pairAside) {
        uint256 snapshot = vm.snapshotState();
        vm.mockCallRevert(
            token, abi.encodeWithSignature("balanceOf(address)", address(manager)), reason
        );
        vm.startStateDiffRecording();
        vm.prank(address(pool));
        balancer.beforeSwap(address(this), unit, token);
        assertEq(_plans(vm.stopAndReturnStateDiff()), 1, "planned once");
        (until,) = balancer.benchedCandidate(address(pool), unit, token, 0, 0);
        (,, pairAside) = balancer.candidatesAside(address(pool), unit, token, 0);
        vm.revertToState(snapshot);
    }

    /// The plans in `accesses`: the planner reads the pool's weights once a plan. Every
    /// read is counted, reverted or not.
    function _plans(Vm.AccountAccess[] memory accesses) internal view returns (uint256 count) {
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].account != address(pool)) continue;
            bytes memory data = accesses[index].data;
            if (data.length < 4) continue;
            if (bytes4(data) == IndexPool.weights.selector) count++;
        }
    }
}
