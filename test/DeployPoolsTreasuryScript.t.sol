// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SzrWorld } from "./utils/SzrWorld.sol";
import { MockMetricFactory } from "./utils/metric/MockMetricPool.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { DeployPoolsTreasury } from "../script/DeployPoolsTreasury.s.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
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

    function _run() internal returns (SzrPoolsTreasury treasury, IIndexPools pools) {
        IndexPools made;
        (treasury, made) = script.run(core, IMetricFactory(address(metricFactory)));
        pools = IIndexPools(address(made));
    }

    function test_deploysThePoolsAndATreasuryThatIsTheirProtocol() public {
        // With no key given, the broadcaster is Foundry's default sender.
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        (SzrPoolsTreasury treasury, IIndexPools pools) = _run();
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce + 4, "three creations, treasury");
        assertEq(address(treasury), vm.computeCreateAddress(DEFAULT_SENDER, nonce + 3));
        assertEq(pools.protocol(), address(treasury));
        assertEq(address(pools.liquidity()), address(locker));
        assertEq(address(treasury.pools()), address(pools));
        assertEq(treasury.szr(), address(core.token()));
        assertEq(treasury.weth(), address(backing));
        assertEq(address(treasury.poolManager()), address(manager));
        assertEq(address(treasury.metricFactory()), address(metricFactory));
        // H-1: the pool manager is registered by the pools' constructor, so it is a venue from
        // the block after deployment, before any pool can exist.
        assertFalse(pools.isVenue(address(manager)), "not yet, in the deployment block");
        vm.roll(block.number + 1);
        assertTrue(pools.isVenue(address(manager)), "a venue from the next block");
        (address adapter,) = pools.venueOf(address(manager));
        assertTrue(pools.isAdapter(adapter), "its adapter is approved");
        // The aux module was made for the same treasury, or the pools would have refused it.
        assertTrue(pools.aux().code.length != 0);
    }

    function test_runsTwiceFromTheSameBroadcaster() public {
        (SzrPoolsTreasury first,) = _run();
        (SzrPoolsTreasury second, IIndexPools pools) = _run();
        assertTrue(address(first) != address(second));
        assertEq(pools.protocol(), address(second));
    }

    function test_refusesAPoolManagerWithoutCode() public {
        vm.etch(address(manager), "");
        vm.expectRevert(DeployPoolsTreasury.MissingPoolManager.selector);
        script.run(core, IMetricFactory(address(metricFactory)));
    }

    function test_refusesWhatIsWrong() public {
        IMetricFactory factory = IMetricFactory(address(metricFactory));
        vm.expectRevert(DeployPoolsTreasury.MissingCore.selector);
        script.run(SzrCore(address(0xdead)), factory);
        vm.expectRevert(DeployPoolsTreasury.MissingMetricFactory.selector);
        script.run(core, IMetricFactory(address(0xbeef)));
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
        script.run(bare, factory);
    }
}
