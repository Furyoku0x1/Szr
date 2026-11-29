// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm, VmSafe } from "forge-std/Vm.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { StuffedWorld } from "./IndexBalancerStuffed.t.sol";

/// @dev Survivor of the mutation pass of `docs/specs/index-test-gaps.md` in today's
/// largest-first tries: after a try that ran out of gas on a full share, only the smallest
/// size is tried.
contract IndexBalancerGapsSmallestTest is StuffedWorld {
    /// A deep venue under 80 dust rungs, the walk answering one wei: that first size fails
    /// at once, the whole gap runs out of gas crossing the rungs on half the budget, and
    /// then only the eighth is tried, which pays. Three tries in all.
    function testAfterAFullShareRunsOutOnlyTheEighthIsTried() public {
        _stuffedWorld(HIGH_GAS, 0, STUFFED_DEPTH, 80);
        vm.mockCall(
            address(balancer.sizer()),
            abi.encodeWithSelector(IndexSizer.size.selector),
            abi.encode(uint256(1), uint256(1e18), false)
        );
        (Cycle memory cycle,, uint256 first,) = balancer.planned(address(pool), a, b);
        assertEq(first, 1, "the walk's one wei");
        uint256 whole = balancer.whole(cycle);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: HIGH_GAS }(address(this), a, b);
        assertEq(_attempts(), 3, "the first, the whole, the eighth");
        assertEq(_spend(vm.getRecordedLogs()), whole >> 3, "the eighth stood");
    }

    function _attempts() internal returns (uint256 count) {
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].kind != VmSafe.AccountAccessKind.Call) continue;
            if (accesses[index].account != address(balancer)) continue;
            if (accesses[index].data.length < 4) continue;
            if (bytes4(accesses[index].data) == IndexBalancer.attempt.selector) count++;
        }
    }

    function _spend(Vm.Log[] memory logs) internal pure returns (uint256 spend) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != IndexBalancer.Balanced.selector) continue;
            (spend,) = abi.decode(logs[index].data, (uint256, uint256));
        }
    }
}
