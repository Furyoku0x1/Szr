// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexSettings } from "../src/index/IndexSettings.sol";
import { IndexPlanner } from "../src/index/IndexPlanner.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev `IndexBalancerLows.t.sol`'s check of the balancer's modules, kept apart for
/// Foundry's contract size limit: this contract carries the balancer's creation code.
contract IndexBalancerLowsModulesTest is BalancerWorld {
    /// A balancer given a settings module or a planner built for another reader, or another
    /// factory, is refused.
    function testWrongModuleIsRefused() public {
        IndexMetric metric = new IndexMetric(IMetricFactory(address(metricFactory)));
        IndexMetric other = new IndexMetric(IMetricFactory(address(metricFactory)));
        IndexPlanner planner_ = _planner(manager, factory, metric);
        IndexSettings settings_ = new IndexSettings(manager, factory, other);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        new IndexBalancer(manager, factory, metric, settings_, planner_);
        IndexPoolFactory another =
            new IndexPoolFactory(ISzrLiquidity(address(liquidity)), protocol);
        IndexSettings elsewhere = new IndexSettings(manager, another, metric);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        new IndexBalancer(manager, factory, metric, elsewhere, planner_);
        IndexSettings ok = new IndexSettings(manager, factory, metric);
        IndexPlanner wrong = _planner(manager, factory, other);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        new IndexBalancer(manager, factory, metric, ok, wrong);
        wrong = _planner(manager, another, metric);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        new IndexBalancer(manager, factory, metric, ok, wrong);
        wrong = _planner(IPoolManager(makeAddr("manager")), factory, metric);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        new IndexBalancer(manager, factory, metric, ok, wrong);
        assertGt(
            address(new IndexBalancer(manager, factory, metric, ok, planner_)).code.length, 0
        );
    }

    /// @dev A planner from its artifact, so that this test contract does not carry its
    /// creation code.
    function _planner(IPoolManager manager_, IndexPoolFactory factory_, IndexMetric metric_)
        internal
        returns (IndexPlanner)
    {
        return IndexPlanner(
            deployCode("IndexPlanner.sol:IndexPlanner", abi.encode(manager_, factory_, metric_))
        );
    }
}
