// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsHooksBase, PoolsHook } from "./utils/IndexPoolsHookMocks.sol";

/// @notice Sweeps of the gas given to a swap, from far too little to plenty: invariants 5 and 6
/// of the spec.
contract IndexPoolsGasSweepTest is IndexPoolsHooksBase {
    uint32 internal H;

    function setUp() public override {
        super.setUp();
        H = gasSmall;
    }

    PoolsHook internal hook;
    uint256 internal id;
    address[] internal list;
    bytes internal data;

    function _setup(bool approved) internal {
        hook = _newHook();
        (id, list) = _fresh(address(hook), H, approved);
        data = _swapData(_one(id, list, 1e18));
        _probe(data, 30_000_000);
    }

    function _top() internal view returns (uint256) {
        return 3 * _full(H) + 400_000;
    }

    function _counts(uint256 gas) internal returns (bool ok, uint256 before_, uint256 after_) {
        uint256 snapshot = vm.snapshotState();
        (ok,) = address(pools).call{ gas: gas }(data);
        before_ = hook.beforeCount();
        after_ = hook.afterCount();
        vm.revertToState(snapshot);
    }

    // ---------------------------------------------------------------- invariant 5

    /// A hook that fails when handed less than `hookGas`: no swap may succeed while it did.
    function testApprovedSwapNeverSucceedsWhileAShortHookFailed() public {
        _noSuccessWhileShortFailed(true);
    }

    function testUnapprovedSwapNeverSucceedsWhileAShortHookFailed() public {
        _noSuccessWhileShortFailed(false);
    }

    function _noSuccessWhileShortFailed(bool approved) internal {
        _setup(approved);
        hook.setMode(PoolsHook.Mode.ShortFails);
        hook.setExpected(H);
        uint256 top = _top();
        uint256 passed;
        for (uint256 gas = 60_000; gas <= top; gas += top / 280) {
            (bool ok, uint256 before_, uint256 after_) = _counts(gas);
            if (!ok) continue;
            passed++;
            assertEq(before_, 1, "a swap passed but the before hook did not succeed");
            assertEq(after_, 1, "a swap passed but the after hook did not succeed");
        }
        assertGt(passed, 5, "the sweep reaches passing levels");
    }

    /// The same around the approved edges, a gas unit at a time.
    function testApprovedFineSweepAroundTheEdge() public {
        _setup(true);
        hook.setMode(PoolsHook.Mode.Revert);
        uint256 edge = _search(data, 100_000, 10_000_000);
        uint256 zone;
        for (uint256 gas = edge - H / 10; gas <= edge + H / 20; gas += H / 1000) {
            hook.setMode(PoolsHook.Mode.Record);
            (bool plain,,) = _counts(gas);
            hook.setMode(PoolsHook.Mode.ShortFails);
            hook.setExpected(H);
            (bool ok, uint256 before_,) = _counts(gas);
            if (ok) {
                assertEq(before_, 1, "passed with a failed hook");
            }
            if (plain) {
                if (!ok) zone++;
            }
        }
        assertGt(zone, 0, "the sweep reaches levels where the hook is short");
    }

    // ---------------------------------------------------------------- honest hooks

    /// An honest hook reverts when short for the work it needs: once a gas level passes,
    /// every higher one does.
    function testApprovedHonestHookIsMonotonic() public {
        _monotonic(true);
    }

    function testUnapprovedHonestHookIsMonotonic() public {
        _monotonic(false);
    }

    function _monotonic(bool approved) internal {
        _setup(approved);
        hook.setMode(PoolsHook.Mode.Honest);
        hook.setHonest(uint256(H) * 4 / 5, uint256(H) * 3 / 5);
        uint256 top = _top() + H;
        bool passed;
        uint256 lowest;
        for (uint256 gas = 60_000; gas <= top; gas += top / 400) {
            (bool ok,) = _probe(data, gas);
            if (passed) {
                assertTrue(ok, "a higher gas level failed after a lower one passed");
            }
            if (ok) {
                if (!passed) lowest = gas;
                passed = true;
            }
        }
        assertTrue(passed, "the sweep reaches a passing level");
        assertGt(lowest, 60_000, "and starts below it");
    }

    // ---------------------------------------------------------------- invariant 6

    function testUnapprovedHookCannotMakeTheSwapRevertWithAmpleGas() public {
        _setup(false);
        _swapOnce();
        uint256 budget = 2 * _full(H) + 3_000_000;
        PoolsHook.Mode[6] memory modes = [
            PoolsHook.Mode.Record,
            PoolsHook.Mode.Burn,
            PoolsHook.Mode.Revert,
            PoolsHook.Mode.Other,
            PoolsHook.Mode.HugeRevert,
            PoolsHook.Mode.ActBurn
        ];
        bytes[3] memory acts = [
            bytes(""),
            abi.encodeCall(IndexPoolsAux.payProtocol, (list[0])),
            abi.encodeCall(IndexPoolsAux.donate, (id, list[0], 1e20))
        ];
        for (uint256 m; m < modes.length; m++) {
            hook.setMode(modes[m]);
            for (uint256 a; a < acts.length; a++) {
                hook.setAct(acts[a], acts[(a + 1) % 3], false);
                (bool ok,) = _probe(data, budget);
                assertTrue(ok, "the hook made the swap revert");
            }
        }
    }

    /// A hook that donates and pays the protocol makes the swap dearer, still within budget.
    function testCostlierSwapStillPassesWithAmpleGas() public {
        _setup(false);
        _swapOnce();
        hook.setAct(
            abi.encodeCall(IndexPoolsAux.donate, (id, list[0], 1e20)),
            abi.encodeCall(IndexPoolsAux.payProtocol, (list[0])),
            false
        );
        uint256 budget = 2 * _full(H) + 3_000_000;
        (bool ok,) = address(pools).call{ gas: budget }(data);
        assertTrue(ok, "swap one");
        assertTrue(hook.actOk(), "the after hook paid the protocol");
        assertEq(hook.acts(), 2, "both acts ran");
        assertGt(pools.unreleased(id, list[0]), 0, "the donation is releasing");
        (ok,) = address(pools).call{ gas: budget }(data);
        assertTrue(ok, "swap two");
    }

    function _swapOnce() internal {
        pools.swap(_one(id, list, 1e18), address(this), FAR);
        assertGt(pools.owed(list[0]), 0, "the protocol has something to be paid");
    }
}
