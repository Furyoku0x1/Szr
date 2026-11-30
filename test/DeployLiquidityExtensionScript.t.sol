// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { MockMetricFactory } from "./utils/metric/MockMetricPool.sol";
import { DeployLiquidityExtensions } from "../script/DeployLiquidityExtensions.s.sol";
import { V4LiquidityExtension } from "../src/extensions/V4LiquidityExtension.sol";
import { MetricLiquidityExtension } from "../src/extensions/MetricLiquidityExtension.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";

contract DeployLiquidityExtensionScriptTest is MarketsWorld {
    address internal constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;

    function test_deploysBothExtensionsWithTheGivenAddresses() public {
        MockMetricFactory factory = new MockMetricFactory();
        DeployLiquidityExtensions script = _script();
        (V4LiquidityExtension v4, MetricLiquidityExtension metric) = script.run(
            DeployLiquidityExtensions.Config(locker, IMetricFactory(address(factory)))
        );
        assertEq(address(v4.liquidity()), address(locker));
        assertEq(address(metric.liquidity()), address(locker));
        assertEq(address(metric.factory()), address(factory));
        assertEq(address(v4.factory()), address(factory));
    }

    function test_runsFromTheEnvironmentWithNoArbitrageHook() public {
        vm.setEnv("LIQUIDITY", vm.toString(address(locker)));
        // The default Metric factory address, given code, so no other variable is written.
        vm.etch(METRIC_FACTORY, address(new MockMetricFactory()).code);
        DeployLiquidityExtensions script = _script();
        (V4LiquidityExtension v4, MetricLiquidityExtension metric) = script.run();
        assertEq(address(v4.liquidity()), address(locker));
        assertEq(address(metric.liquidity()), address(locker));
    }

    function test_revertsWithoutCodeAtAnAddress() public {
        DeployLiquidityExtensions script = _script();
        IMetricFactory none = IMetricFactory(address(0xdead));
        vm.expectRevert(DeployLiquidityExtensions.MissingMetricFactory.selector);
        script.run(DeployLiquidityExtensions.Config(locker, none));
    }

    // From the artifact, so this test does not carry both extensions' creation code.
    function _script() internal returns (DeployLiquidityExtensions) {
        return DeployLiquidityExtensions(
            deployCode("DeployLiquidityExtensions.s.sol:DeployLiquidityExtensions")
        );
    }
}
