// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { Vm } from "forge-std/Vm.sol";
import { IERC20 } from "forge-std/interfaces/IERC20.sol";
import { IMetricPool } from "../../src/interfaces/metric/IMetricPool.sol";
import { MetricBook } from "../../src/pricers/lib/MetricBook.sol";
import { IndexPool } from "../../src/index/IndexPool.sol";
import { IndexBalancer } from "../../src/index/IndexBalancer.sol";
import { IndexMetric } from "../../src/index/IndexMetric.sol";
import { IndexBalancerState } from "../../src/index/IndexBalancerState.sol";
import { IndexBalancerForkBase } from "./IndexBalancerForkBase.sol";

interface IMetricPoolSlots {
    function extsload(bytes32 slot) external view returns (bytes32);
}

interface IMetricPausable {
    function setPause(uint8 level) external;
}

/// @dev A live Metric stock pool paused, beside the same token's live v4 pool, as on the
/// evening of 2026-11-29 (`docs/specs/index-balancer-mainnet.md`, section 2). The RPC does
/// not serve the state of the blocks seen then, so the pause is made at the latest block by
/// Metric's factory, which owns it. Skipped unless FORK_RPC_URL is set:
///     FORK_RPC_URL=https://rpc.mainnet.chain.robinhood.com \
///         forge test --match-path test/fork/IndexBalancerPausedFork.t.sol -vv
contract IndexBalancerPausedForkTest is IndexBalancerForkBase {
    address internal constant METRIC_NVDA = 0xBc6426CdBCE142dfbff33303dc0923509f61eedc;
    /// Both hook calls of a swap once the gap is closed, and the swap itself, at most.
    uint256 internal constant QUIET = HOOK_GAS / 4 + 500_000;

    /// NVDA is listed on its Metric pool first, then on its v4 pool.
    function _routesFor(address token)
        internal
        view
        override
        returns (IndexBalancerState.Route[] memory routes)
    {
        routes = new IndexBalancerState.Route[](2);
        routes[0].metric = true;
        routes[0].pool = METRIC_NVDA;
        routes[1] = IndexBalancerState.Route(false, venueOf[token], address(0));
    }

    function testPausedLiveMetricBesideV4() public onlyFork {
        vm.prank(METRIC_FACTORY);
        IMetricPausable(METRIC_NVDA).setPause(1);
        try IMetricPool(METRIC_NVDA).getSellAndBuyPrices() {
            console.log("paused pool's price read succeeds");
        } catch (bytes memory reason) {
            console.log("paused pool's price read reverts with");
            console.logBytes(reason);
        }
        // Its price still reads, but the pause byte is set, so the reader finds no price.
        assertEq(uint8(uint256(IMetricPoolSlots(METRIC_NVDA).extsload(0))), 1, "pause byte");
        IndexMetric reader = balancer.metric();
        vm.expectRevert(MetricBook.NoPrice.selector);
        reader.read(METRIC_NVDA, NVDA < USDG ? NVDA : USDG);
        address[] memory list = new address[](2);
        (list[0], list[1]) = NVDA < USDG ? (NVDA, USDG) : (USDG, NVDA);
        IndexPool pool = _pool(list, _equalWeights(2), 200_000, _indexOf(list, NVDA), 0.03e18);
        uint256 metricNvda = IERC20(NVDA).balanceOf(METRIC_NVDA);
        uint256 metricUsdg = IERC20(USDG).balanceOf(METRIC_NVDA);
        uint256 venueBefore = _price(NVDA);
        for (uint256 index; index < 5; index++) {
            vm.recordLogs();
            uint256 used = _swap(pool, index);
            (uint256 balanced, uint256 asides) = _scan();
            console.log("paused Metric beside v4: swap, gas, balanced", index, used, balanced);
            assertEq(asides, 0, "nothing set aside");
            if (index == 0) assertGe(balanced, 1, "the v4 venue closed the gap");
            if (index > 0) assertLt(used, QUIET, "quiet once the gap is closed");
        }
        assertTrue(_price(NVDA) != venueBefore, "the v4 venue traded");
        assertEq(IERC20(NVDA).balanceOf(METRIC_NVDA), metricNvda, "Metric untouched");
        assertEq(IERC20(USDG).balanceOf(METRIC_NVDA), metricUsdg, "Metric untouched");
        _unpause(pool);
    }

    /// The pause lifted: the pool reads again, unless its feed is down, and a keeper call
    /// goes through. Whether it uses Metric depends on the live prices, so it is reported.
    function _unpause(IndexPool pool) internal {
        vm.prank(METRIC_FACTORY);
        IMetricPausable(METRIC_NVDA).setPause(0);
        address low = NVDA < USDG ? NVDA : USDG;
        try balancer.metric().read(METRIC_NVDA, low) {
            console.log("after the pause, the pool reads");
        } catch {
            console.log("after the pause, still no price: the feed is down");
            return;
        }
        uint256 metricNvda = IERC20(NVDA).balanceOf(METRIC_NVDA);
        uint256 profit = balancer.balance(address(pool), NVDA, USDG);
        bool used = IERC20(NVDA).balanceOf(METRIC_NVDA) != metricNvda;
        console.log("after the pause: keeper profit, Metric used", profit, used);
    }

    /// A small swap each way in turn, cold. Returns its whole gas.
    function _swap(IndexPool pool, uint256 index) internal returns (uint256 used) {
        (address tokenIn, address tokenOut) = index % 2 == 0 ? (USDG, NVDA) : (NVDA, USDG);
        uint256 amount = tokenIn == USDG ? 100e6 : 100e6 * 1e18 / _price(NVDA);
        vm.cool(address(MANAGER));
        vm.cool(address(balancer));
        vm.cool(address(pool));
        vm.cool(METRIC_NVDA);
        uint256 before = gasleft();
        pool.swap(tokenIn, tokenOut, amount, true, 0, address(this), FAR);
        used = before - gasleft();
    }

    function _scan() internal returns (uint256 balanced, uint256 asides) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            bytes32 topic = logs[index].topics[0];
            if (topic == IndexBalancer.Balanced.selector) balanced++;
            if (topic == IndexBalancer.SetAside.selector) asides++;
        }
    }
}
