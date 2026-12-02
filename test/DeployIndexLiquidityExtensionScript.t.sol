// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MarketsWorld } from "./ArbitrageMarkets.t.sol";
import { MockMetricFactory } from "./utils/metric/MockMetricPool.sol";
import { DeployIndexPositions } from "../script/DeployIndexPositions.s.sol";
import { IndexLiquidityExtension } from "../src/extensions/IndexLiquidityExtension.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexPositions } from "../src/index/IndexPositions.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";

contract DeployIndexLiquidityExtensionScriptTest is MarketsWorld {
    address internal constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;

    function test_deploysPositionsAndTheExtension() public {
        MockMetricFactory metric = new MockMetricFactory();
        IndexPoolFactory indexFactory = _indexFactory();
        // From the artifact, so this test does not carry both contracts' creation code.
        DeployIndexPositions script =
            DeployIndexPositions(deployCode("DeployIndexPositions.s.sol:DeployIndexPositions"));
        (IndexPositions positions, IndexLiquidityExtension extension) = script.run(
            DeployIndexPositions.Config(locker, IMetricFactory(address(metric)), indexFactory)
        );
        assertEq(address(positions.poolManager()), address(manager));
        assertEq(positions.indexFactory(), address(indexFactory));
        assertEq(address(extension.liquidity()), address(locker));
        assertEq(address(extension.factory()), address(metric));
        assertEq(address(extension.positions()), address(positions));
        assertEq(address(extension.indexFactory()), address(indexFactory));
    }

    /// Both ways to name the factory, in one test, in sequence: `vm.setEnv` is process-wide,
    /// and two tests setting the same names ran in parallel and failed. The name the other
    /// scripts use, `INDEX_POOL_FACTORY`, is read first; `INDEX_FACTORY` only where that is
    /// unset (zero). With the first set, the second is a string that is not an address: the
    /// script must never read it.
    function test_runsFromTheEnvironmentWithNoArbitrageHook() public {
        IndexPoolFactory indexFactory = _indexFactory();
        vm.setEnv("LIQUIDITY", vm.toString(address(locker)));
        // The default Metric factory address, given code, so no other variable is written.
        vm.etch(METRIC_FACTORY, address(new MockMetricFactory()).code);
        // Only the old name: the newer is reset to zero, read as unset.
        vm.setEnv("INDEX_POOL_FACTORY", vm.toString(address(0)));
        vm.setEnv("INDEX_FACTORY", vm.toString(address(indexFactory)));
        DeployIndexPositions script =
            DeployIndexPositions(deployCode("DeployIndexPositions.s.sol:DeployIndexPositions"));
        (, IndexLiquidityExtension extension) = script.run();
        assertEq(address(extension.liquidity()), address(locker));
        // Only the newer name, the old one not an address.
        vm.setEnv("INDEX_POOL_FACTORY", vm.toString(address(indexFactory)));
        vm.setEnv("INDEX_FACTORY", "not an address");
        script =
            DeployIndexPositions(deployCode("DeployIndexPositions.s.sol:DeployIndexPositions"));
        (IndexPositions positions,) = script.run();
        assertEq(positions.indexFactory(), address(indexFactory));
    }

    /// A factory made against another Liquidity is refused: positions and the extension
    /// would be bound to two different lockers.
    function test_revertsForAFactoryOfAnotherLiquidity() public {
        DeployIndexPositions script =
            DeployIndexPositions(deployCode("DeployIndexPositions.s.sol:DeployIndexPositions"));
        IMetricFactory metric = IMetricFactory(address(new MockMetricFactory()));
        IndexPoolFactory foreign = IndexPoolFactory(
            deployCode("IndexPoolFactory.sol:IndexPoolFactory", abi.encode(desk, desk))
        );
        vm.expectRevert(DeployIndexPositions.WrongLiquidity.selector);
        script.run(DeployIndexPositions.Config(locker, metric, foreign));
    }

    function test_revertsWithoutCodeAtAnAddress() public {
        DeployIndexPositions script =
            DeployIndexPositions(deployCode("DeployIndexPositions.s.sol:DeployIndexPositions"));
        IMetricFactory metric = IMetricFactory(address(new MockMetricFactory()));
        vm.expectRevert(DeployIndexPositions.MissingIndexFactory.selector);
        script.run(
            DeployIndexPositions.Config(locker, metric, IndexPoolFactory(address(0xdead)))
        );
    }

    function _indexFactory() internal returns (IndexPoolFactory) {
        return IndexPoolFactory(
            deployCode("IndexPoolFactory.sol:IndexPoolFactory", abi.encode(locker, desk))
        );
    }
}
