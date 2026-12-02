// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev A Metric-only candidate under a non-zero minimum profit. I2 (the fallback sizes for a
/// walk that ended at a bin's edge) was removed (`docs/specs/index-balancer-amsterdam.md`,
/// K2): the sizer could not tell the edge from a leg's price alone. These pin what is left:
/// a complete walk under the minimum is not tried and sets nothing aside, mid-bin or a
/// sliver from the edge, and a v4 venue beside the Metric one is planned as before. The
/// launch rule is in the runbook: a Metric token also lists a v4 venue, `minimumProfit` 0.
contract IndexBalancerMetricEdgeTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(FULL_HOOK_GAS, list, _equal(2), _amounts(1000e18, 1000e18));
    }

    /// The minimum profit set a little above what the complete walk predicts for the
    /// candidate, so the walk ends complete and under it.
    function _minimumAboveTheWalk() internal {
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        (, uint256 predicted,) = balancer.sizer().size(cycle);
        assertGt(predicted, 0, "the walk predicts a profit");
        uint256 worth = predicted * cycle.worth / (1 << 96) * cycle.worth / (1 << 96);
        settings.setLimits(address(pool), 1e15, worth * 2);
        _apply(pool, token);
    }

    /// The call before a swap on the pair: its hook gas, the tries it made and what it set
    /// aside.
    function _call() internal returns (uint256 spent, uint256 tries, uint256 asides) {
        vm.recordLogs();
        vm.startStateDiffRecording();
        uint256 before = gasleft();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: FULL_HOOK_GAS }(address(this), unit, token);
        spent = before - gasleft();
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        for (uint256 index; index < accesses.length; index++) {
            if (accesses[index].account != address(balancer)) continue;
            if (accesses[index].data.length < 4) continue;
            if (bytes4(accesses[index].data) == IndexBalancer.attempt.selector) tries++;
        }
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) asides++;
        }
    }

    /// An honest Metric candidate whose walk ended in the middle of its bin, just under the
    /// minimum: its optimum, complete, so it is not tried and nothing is set aside (the broad
    /// first version of this rule tried it, set it aside and cost 219,263 → 694,344 of hook
    /// gas).
    function testAMetricCandidateUnderTheMinimumMidBinIsNotTried() public {
        MockBinPool venue = _metricVenue(token, unit, 1.05e18, 2000e18, true);
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        _minimumAboveTheWalk();
        (uint256 spent, uint256 tries, uint256 asides) = _call();
        console2.log("mid-bin under the minimum: hook gas", spent);
        assertEq(tries, 0, "not tried");
        assertEq(asides, 0, "nothing set aside");
    }

    /// A known limit: the same candidate whose reading's bin ends a sliver from its price is
    /// not planned either, though the venue might fill past the edge: nothing is tried and
    /// nothing is set aside.
    function testAMetricCandidateASliverFromItsBinEdgeIsNotTriedAKnownLimit() public {
        MockBinPool venue = _metricVenue(token, unit, 1.05e18, 2000e18, true);
        _attachRoutes(pool, unit, token, _metricRoutes(address(venue)), 1e15, 0);
        _minimumAboveTheWalk();
        address low = token < unit ? token : unit;
        uint256[5] memory book = venue.reader().read(address(venue), low);
        book[3] = book[0] * (1e9 - 1) / 1e9;
        book[4] = book[0] * (1e9 + 1) / 1e9;
        vm.mockCall(
            address(balancer.metric()),
            abi.encodeWithSelector(IndexMetric.read.selector, address(venue), low),
            abi.encode(book)
        );
        (, uint256 tries, uint256 asides) = _call();
        assertEq(tries, 0, "not tried");
        assertEq(asides, 0, "nothing set aside");
    }

    /// With a v4 venue beside it, the v4 candidate is still the one planned.
    function testAV4VenueBesideItIsPlannedAsBefore() public {
        MockBinPool venue = _metricVenue(token, unit, 1.05e18, 2000e18, true);
        IndexBalancerState.Route[] memory both = new IndexBalancerState.Route[](2);
        both[0] = _metricRoutes(address(venue))[0];
        both[1] = _routes(_venue(token, unit, 1.06e18, DEEP, 3000))[0];
        _attachRoutes(pool, unit, token, both, 1e15, 0);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), token, unit);
        assertEq(cycle.sellPool, address(0), "the v4 venue, with the better price, is planned");
        assertGt(balancer.balance(address(pool), token, unit), 0, "and captures");
    }
}
