// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexMetric } from "../../src/index/IndexMetric.sol";
import { IndexBalancer } from "../../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../../src/index/IndexBalancerState.sol";
import { IMetricPool } from "../../src/interfaces/metric/IMetricPool.sol";
import { IndexBalancerForkBase } from "./IndexBalancerForkBase.sol";

/// @dev `FULL_TRY_GAS` (2,300,000) against live figures, and a live Metric pool passing the
/// balancer's `Lost(~tag)` through (`docs/specs/index-balancer-amsterdam.md`, G3 and G4).
/// Run under both profiles; the figures are for the Amsterdam one:
///   FORK_RPC_URL=https://rpc.mainnet.chain.robinhood.com FOUNDRY_PROFILE=amsterdam forge
///   test --match-path "test/fork/IndexBalancerFullTryFork.t.sol" -vv
contract IndexBalancerFullTryForkTest is IndexBalancerForkBase {
    address internal constant METRIC_NVDA = 0xBc6426CdBCE142dfbff33303dc0923509f61eedc;
    address internal constant METRIC_TSLA = 0x99932C7660dD58cf19f0e82e97F288d88d033480;
    mapping(address token => bool) internal onMetric;
    bool internal bothRoutes;

    function _live(address metric) internal returns (bool) {
        try IMetricPool(metric).getSellAndBuyPrices() returns (uint128 sell, uint128) {
            return sell != 0;
        } catch {
            return false;
        }
    }

    function _routesFor(address token)
        internal
        view
        override
        returns (IndexBalancerState.Route[] memory routes)
    {
        if (bothRoutes) {
            // The live Metric venue, then the live v4 venue: the Metric one refuses (mocked).
            routes = new IndexBalancerState.Route[](2);
            if (token == NVDA) {
                routes[0].metric = true;
                routes[0].pool = METRIC_NVDA;
                routes[1].venue = venueOf[token];
                return routes;
            }
            routes = new IndexBalancerState.Route[](1);
            routes[0].venue = venueOf[token];
            return routes;
        }
        routes = new IndexBalancerState.Route[](1);
        if (onMetric[token]) {
            routes[0].metric = true;
            routes[0].pool = token == NVDA ? METRIC_NVDA : METRIC_TSLA;
        } else {
            routes[0].venue = venueOf[token];
        }
    }

    /// Every account a first call touches, cold, the balancer's modules and the venues too.
    function _cool(IndexPool pool) internal {
        address[10] memory touched = [
            address(pool),
            address(balancer),
            balancer.planner(),
            address(balancer.sizer()),
            address(balancer.metric()),
            address(settings),
            address(factory),
            address(MANAGER),
            METRIC_NVDA,
            METRIC_TSLA
        ];
        for (uint256 index; index < touched.length; index++) {
            vm.cool(touched[index]);
        }
        vm.cool(NVDA);
        vm.cool(TSLA);
        vm.cool(USDG);
    }

    function _call(IndexPool pool, address tokenIn, address tokenOut)
        internal
        returns (uint256)
    {
        _cool(pool);
        uint256 before = gasleft();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), tokenIn, tokenOut);
        return before - gasleft();
    }

    /// The first try is the call with a gap less the call with none, each from cold.
    function _firstTry(
        address[] memory list,
        address tokenIn,
        address tokenOut,
        string memory name
    ) internal returns (uint256 first) {
        uint256 snapshot = vm.snapshotState();
        uint256 plan =
            _call(_pool(list, _equalWeights(list.length), 300_000, 0, 0), tokenIn, tokenOut);
        vm.revertToState(snapshot);
        IndexPool gapped =
            _pool(list, _equalWeights(list.length), 300_000, _indexOf(list, NVDA), 0.03e18);
        uint256 withTry = _call(gapped, tokenIn, tokenOut);
        first = withTry > plan ? withTry - plan : 0;
        console.log(name);
        console.log("  plan only", plan);
        console.log("  first try", first);
        console.log("  FULL_TRY_GAS 2300000");
    }

    /// NVDA against TSLA through two v4 venues, the unit outside the pool.
    function testTwoHopFirstTryGas() public onlyFork {
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < TSLA ? (NVDA, TSLA) : (TSLA, NVDA);
        _firstTry(list, NVDA, TSLA, "FORK two-hop v4 first try");
    }

    /// NVDA sold on its live Metric venue, the unit in the pool.
    function testMetricFirstTryGas() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        onMetric[NVDA] = true;
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < USDG ? (NVDA, USDG) : (USDG, NVDA);
        _firstTry(list, NVDA, USDG, "FORK live Metric first try");
    }

    function _pairList() internal pure returns (address[] memory list) {
        list = new address[](2);
        (list[0], list[1]) = NVDA < TSLA ? (NVDA, TSLA) : (TSLA, NVDA);
    }

    /// NVDA sold for the unit on live Metric, the unit sold for TSLA on v4 (`_metricLast`).
    function testMetricThenV4FirstTryGas() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        onMetric[NVDA] = true;
        uint256 first = _firstTry(_pairList(), NVDA, TSLA, "FORK Metric sell, v4 buy");
        assertLt(first, 2_300_000, "under FULL_TRY_GAS");
    }

    /// NVDA sold on v4, the unit sold for TSLA on live Metric.
    function testV4ThenMetricFirstTryGas() public onlyFork {
        if (!_live(METRIC_TSLA)) return vm.skip(true);
        onMetric[TSLA] = true;
        uint256 first = _firstTry(_pairList(), NVDA, TSLA, "FORK v4 sell, Metric buy");
        assertLt(first, 2_300_000, "under FULL_TRY_GAS");
    }

    /// NVDA sold on live Metric, the unit sold for TSLA on live Metric.
    function testTwoMetricFirstTryGas() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        if (!_live(METRIC_TSLA)) return vm.skip(true);
        onMetric[NVDA] = true;
        onMetric[TSLA] = true;
        uint256 first = _firstTry(_pairList(), NVDA, TSLA, "FORK two Metric venues");
        assertLt(first, 2_300_000, "under FULL_TRY_GAS");
    }

    /// A Metric-sold size that loses (the index pool returns too little to pay Metric for the
    /// units, `Lost(~tag)` through the live pool's callback) reaches the balancer as
    /// `Unprofitable` and its candidate is set aside: that is only possible if the live pool
    /// passes the callback's revert data through unchanged.
    function testALosingMetricSoldSizeIsSetAsideOnALivePool() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        onMetric[NVDA] = true;
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < TSLA ? (NVDA, TSLA) : (TSLA, NVDA);
        IndexPool pool = _pool(list, _equalWeights(2), 300_000, _indexOf(list, NVDA), 0.03e18);
        vm.mockCall(
            address(pool),
            abi.encodeWithSelector(IndexPool.swap.selector),
            abi.encode(uint256(1), uint256(1))
        );
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), TSLA, NVDA);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 asides;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) asides++;
        }
        assertGe(asides, 1, "the losing Metric-sold candidate is set aside");
    }

    /// A Metric refusal at the launch allowance, through the pool (not an unlimited call):
    /// NVDA's routes are the live Metric venue, whose reading is made to promise more and
    /// whose swap is mocked to refuse, then its live v4 venue. Round 1's try is given a full
    /// try's gas and refuses quickly, so its candidate is set aside; round 2 captures through
    /// v4. The stipends, recorded with scratch logging in `_tries` on 2026-12-01 (not kept):
    /// round 1 2,690,243 today and 2,689,246 under Amsterdam (the refusal used about 476,000
    /// and 480,000); round 2 2,353,687 today and 2,306,582 under Amsterdam, which a second
    /// refusal would find barely over `FULL_TRY_GAS` (2.3M): the margin the review's
    /// finding 5 calls tight. Asserts what is set aside and that v4 captures.
    function testARefusalAtTheLaunchAllowanceThroughThePool() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < TSLA ? (NVDA, TSLA) : (TSLA, NVDA);
        uint256 hookGas = uint256(HOOK_GAS);
        assertEq(hookGas, 6_000_000, "the launch allowance");
        minimumGap = 1e15;
        bothRoutes = true;
        IndexPool pool = _pool(list, _equalWeights(2), 300_000, _indexOf(list, NVDA), 0.03e18);
        assertEq(pool.hookGas(), hookGas, "the pool's allowance");
        // Its reading is made to promise 10% more, so that it is the candidate planned first.
        address low = NVDA < USDG ? NVDA : USDG;
        uint256[5] memory book = balancer.metric().read(METRIC_NVDA, low);
        uint256 up = NVDA < USDG ? 105 : 95;
        book[0] = book[0] * up / 100;
        book[3] = book[3] * up / 100;
        book[4] = book[4] * up / 100;
        vm.mockCall(
            address(balancer.metric()),
            abi.encodeWithSelector(IndexMetric.read.selector, METRIC_NVDA, low),
            abi.encode(book)
        );
        vm.mockCallRevert(METRIC_NVDA, abi.encodeWithSelector(IMetricPool.swap.selector), "no");
        address tokenIn = TSLA;
        _fund(tokenIn, address(this), 1e24);
        IERC20(tokenIn).approve(address(pool), type(uint256).max);
        vm.recordLogs();
        pool.swap{ gas: 14_000_000 }(tokenIn, NVDA, 1e6, true, 0, address(this), FAR);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 asides;
        uint256 balanced;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.SetAside.selector) asides++;
            if (logs[index].topics[0] == IndexBalancer.Balanced.selector) balanced++;
        }
        console.log("set aside, balanced through v4", asides, balanced);
        assertEq(asides, 1, "the refusing Metric candidate is set aside on a full try");
        assertEq(balanced, 1, "and the v4 venue captures in the second round");
    }

    /// The tries a call before a swap made and what it set aside.
    function _tried(IndexPool pool) internal returns (uint256 tries, uint256 asides) {
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(address(pool));
        balancer.beforeSwap{ gas: 6_000_000 }(address(this), USDG, NVDA);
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

    function _liveMetricOnly() internal returns (IndexPool pool) {
        onMetric[NVDA] = true;
        minimumProfit = 1e30;
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < USDG ? (NVDA, USDG) : (USDG, NVDA);
        pool = _pool(list, _equalWeights(2), 300_000, _indexOf(list, NVDA), 0.03e18);
    }

    /// The live Metric venue as the token's only one with a minimum profit its walk ends
    /// under, in the middle of its bin (`docs/specs/index-balancer-amsterdam.md`, J2): the
    /// walk is complete, the candidate is not tried and nothing is set aside.
    function testALiveMetricCandidateMidBinUnderTheMinimumIsNotTried() public onlyFork {
        if (!_live(METRIC_NVDA)) return vm.skip(true);
        IndexPool pool = _liveMetricOnly();
        (uint256 tries, uint256 asides) = _tried(pool);
        console.log("mid-bin: tries, set aside", tries, asides);
        assertEq(tries, 0, "not tried");
        assertEq(asides, 0, "nothing set aside");
    }
}
