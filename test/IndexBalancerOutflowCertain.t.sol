// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev The index pool's own `OutflowLimit` is certain (`docs/specs/index-balancer-amsterdam.md`,
/// E1). The pool raises it in `_checkOutflow` from its stored balances and supply alone, so
/// no gas changes it, and it reaches the balancer's try unchanged because the try's own
/// frames call the pool directly. After three capped cycles leave the cheap token at its
/// floor, the next call's tries all fail with it and the candidate is set aside; the call
/// after that costs under 150,000 where, without the change, every call pays for its failed
/// tries until the window ends.
contract IndexBalancerOutflowCertainTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 3e18, DEEP, 3000), 1e15, 0);
    }

    function _count(bytes32 topic) internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == topic) count++;
        }
    }

    function testTriesRefusedByTheOutflowLimitSetTheCandidateAside() public {
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.afterSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token, 0, 0);
        assertEq(_count(IndexBalancer.Balanced.selector), 3, "three capped cycles");
        // The token is at its floor for the window: a later call's tries are all refused.
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        assertGe(_count(IndexBalancer.SetAside.selector), 1, "set aside");
        // The call after it skips the candidate.
        uint256 before = gasleft();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        uint256 spent = before - gasleft();
        assertLt(spent, 150_000, "a call after it costs less than one try");
    }
}
