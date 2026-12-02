// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { StuffedWorld } from "./IndexBalancerStuffed.t.sol";

/// @dev The residual largest-first measurement, moved out of `IndexBalancerStuffedSeeds.t.sol`
/// for Foundry's contract size limit.
contract IndexBalancerStuffedResidualTest is StuffedWorld {
    /// Residual largest-first: the stuffed venue of 50 and 60 rungs with `minimumProfit`
    /// just under the cut-short walk's prediction, so the candidate has a first size and
    /// today's largest-first loop runs if it fails. At 4.2M a third swap shows whether a
    /// burn on the second repeats. Logged, not asserted.
    function testResidualLargestFirst() public {
        uint256[2] memory counts = [uint256(50), 60];
        uint32[2] memory gases = [LOW_GAS, HIGH_GAS];
        for (uint256 count; count < counts.length; count++) {
            uint256 snapshot = vm.snapshotState();
            _stuffedWorld(HIGH_GAS, 0, STUFFED_DEPTH, counts[count]);
            (Cycle memory cycle,,,) = balancer.planned(address(pool), a, b);
            _cool();
            (, uint256 predicted,) = balancer.sizer().size{ gas: WALK_GAS }(cycle);
            uint256 least = _worth(cycle, predicted) * 99 / 100;
            vm.revertToState(snapshot);
            string memory head = string.concat("STUFF name=residual min=", vm.toString(least));
            for (uint256 gas; gas < gases.length; gas++) {
                snapshot = vm.snapshotState();
                _stuffedWorld(gases[gas], least, STUFFED_DEPTH, counts[count]);
                _row(_head(head, "", gases[gas], counts[count]));
                if (gases[gas] == LOW_GAS) _third(counts[count]);
                vm.revertToState(snapshot);
            }
            snapshot = vm.snapshotState();
            _stuffedWorld(HIGH_GAS, least, STUFFED_DEPTH, counts[count]);
            _look(string.concat("STUFF-PLAN name=residual rungs=", vm.toString(counts[count])));
            vm.revertToState(snapshot);
        }
    }

    /// A third hooked swap after a row's two, logged.
    function _third(uint256 rungs) internal {
        Outcome memory three = _measure();
        console2.log(
            string.concat(
                "STUFF-RESIDUAL hookGas=4.2M rungs=",
                vm.toString(rungs),
                " swap3=",
                vm.toString(three.profit),
                " aside3=",
                vm.toString(three.aside),
                " gas3=",
                vm.toString(three.gas)
            )
        );
    }
}
