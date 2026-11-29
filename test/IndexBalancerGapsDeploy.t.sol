// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexMetric } from "../src/index/IndexMetric.sol";
import { IndexSettings } from "../src/index/IndexSettings.sol";
import { IndexPlanner } from "../src/index/IndexPlanner.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev Stands in for a settings module or a planner, answering whatever it was built with,
/// so that each of the balancer's constructor checks can be met or failed alone.
contract FakeModule {
    IPoolManager public poolManager;
    IndexPoolFactory public factory;
    IndexMetric public metric;

    constructor(IPoolManager poolManager_, IndexPoolFactory factory_, IndexMetric metric_) {
        (poolManager, factory, metric) = (poolManager_, factory_, metric_);
    }
}

/// @dev Survivors of the mutation pass in the balancer's constructor: each of its checks
/// refuses on its own.
contract IndexBalancerGapsDeployTest is BalancerWorld {
    function _deploy(IPoolManager pm, IndexPoolFactory f, IndexMetric m, address s, address p)
        internal
        returns (IndexBalancer)
    {
        return new IndexBalancer(pm, f, m, IndexSettings(s), IndexPlanner(p));
    }

    function _fake(IPoolManager pm, IndexPoolFactory f, IndexMetric m)
        internal
        returns (address)
    {
        return address(new FakeModule(pm, f, m));
    }

    /// A pool manager, a factory or a Metric factory of zero is refused, even with modules
    /// that agree with it.
    function testZeroAddressesAreRefused() public {
        IndexMetric metric = new IndexMetric(IMetricFactory(address(metricFactory)));
        IPoolManager none = IPoolManager(address(0));
        address agree = _fake(none, factory, metric);
        vm.expectRevert(IndexBalancerState.ZeroAddress.selector);
        _deploy(none, factory, metric, agree, agree);
        IndexPoolFactory noFactory = IndexPoolFactory(address(0));
        agree = _fake(manager, noFactory, metric);
        vm.expectRevert(IndexBalancerState.ZeroAddress.selector);
        _deploy(manager, noFactory, metric, agree, agree);
        IndexMetric blind = new IndexMetric(IMetricFactory(address(0)));
        agree = _fake(manager, factory, blind);
        vm.expectRevert(IndexBalancerState.ZeroAddress.selector);
        _deploy(manager, factory, blind, agree, agree);
    }

    /// A settings module built for another pool manager is refused, the planner agreeing.
    function testSettingsForAnotherPoolManagerIsRefused() public {
        IndexMetric metric = new IndexMetric(IMetricFactory(address(metricFactory)));
        address planner = _fake(manager, factory, metric);
        address other = _fake(IPoolManager(makeAddr("manager")), factory, metric);
        vm.expectRevert(IndexBalancerState.WrongModule.selector);
        _deploy(manager, factory, metric, other, planner);
        assertGt(address(_deploy(manager, factory, metric, planner, planner)).code.length, 0);
    }
}
