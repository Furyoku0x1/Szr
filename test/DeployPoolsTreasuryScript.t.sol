// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SzrWorld } from "./utils/SzrWorld.sol";
import { MockMetricFactory } from "./utils/metric/MockMetricPool.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { DeployPoolsTreasury } from "../script/DeployPoolsTreasury.s.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexCustodianFees } from "../src/index/periphery/IndexCustodianFees.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";

/// @dev The script runs in simulation only; nothing here broadcasts.
contract DeployPoolsTreasuryScriptTest is SzrWorld {
    DeployPoolsTreasury internal script;
    MockMetricFactory internal metricFactory;

    function setUp() public override {
        super.setUp();
        metricFactory = new MockMetricFactory();
        // Built from the artifact: the script carries the creation code of four contracts.
        script =
            DeployPoolsTreasury(deployCode("DeployPoolsTreasury.s.sol:DeployPoolsTreasury"));
    }

    function _run(address[] memory custodians)
        internal
        returns (SzrPoolsTreasury treasury, IIndexPools pools, IndexCustodianFees fees)
    {
        IndexPools made;
        (treasury, made, fees) =
            script.run(core, IMetricFactory(address(metricFactory)), custodians);
        pools = IIndexPools(address(made));
    }

    function _assertCollector(IIndexPools pools, address custodian, address fees)
        internal
        view
    {
        assertTrue(pools.isCustodian(custodian), "custodian");
        (address collector,,) = pools.collectorOf(custodian);
        assertEq(collector, fees, "collector");
    }

    function test_deploysThePoolsAndATreasuryThatIsTheirProtocol() public {
        // With no key given, the broadcaster is Foundry's default sender.
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        (SzrPoolsTreasury treasury, IIndexPools pools, IndexCustodianFees fees) =
            _run(new address[](0));
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce + 5, "three creations, setPools, treasury");
        assertEq(address(treasury), vm.computeCreateAddress(DEFAULT_SENDER, nonce + 4));
        assertEq(pools.protocol(), address(treasury));
        assertEq(address(pools.liquidity()), address(locker));
        assertEq(address(treasury.pools()), address(pools));
        assertEq(treasury.szr(), address(core.token()));
        assertEq(treasury.weth(), address(backing));
        assertEq(address(treasury.poolManager()), address(manager));
        assertEq(address(treasury.metricFactory()), address(metricFactory));
        assertEq(address(fees.pools()), address(pools));
        // Unset, the custodians are the pool manager alone.
        _assertCollector(pools, address(manager), address(fees));
        // The aux module was made for the same treasury, or the pools would have refused it.
        assertTrue(pools.aux().code.length != 0);
    }

    function test_eachCustodianGetsTheFeesContractAsCollector() public {
        address[] memory custodians = new address[](2);
        custodians[0] = address(manager);
        custodians[1] = address(locker);
        (, IIndexPools pools, IndexCustodianFees fees) = _run(custodians);
        _assertCollector(pools, address(manager), address(fees));
        _assertCollector(pools, address(locker), address(fees));
    }

    function test_runsTwiceFromTheSameBroadcaster() public {
        (SzrPoolsTreasury first,,) = _run(new address[](0));
        (SzrPoolsTreasury second, IIndexPools pools,) = _run(new address[](0));
        assertTrue(address(first) != address(second));
        assertEq(pools.protocol(), address(second));
    }

    function test_refusesWhatIsWrong() public {
        IMetricFactory factory = IMetricFactory(address(metricFactory));
        address[] memory none = new address[](0);
        vm.expectRevert(DeployPoolsTreasury.MissingCore.selector);
        script.run(SzrCore(address(0xdead)), factory, none);
        vm.expectRevert(DeployPoolsTreasury.MissingMetricFactory.selector);
        script.run(core, IMetricFactory(address(0xbeef)), none);
        SzrCore bare = SzrCore(
            deployCode(
                "SzrCore.sol:SzrCore",
                abi.encode(
                    address(backing),
                    uint256(1e12),
                    address(this),
                    SzrCore.AuctionConfig(4e12, 1, 200_000e18)
                )
            )
        );
        vm.expectRevert(DeployPoolsTreasury.MissingLiquidity.selector);
        script.run(bare, factory, none);
    }

    function test_aGivenCustodianListMustIncludeThePoolManager() public {
        address[] memory custodians = new address[](1);
        custodians[0] = address(locker);
        vm.expectRevert(DeployPoolsTreasury.MissingPoolManagerCustodian.selector);
        script.run(core, IMetricFactory(address(metricFactory)), custodians);
    }
}
