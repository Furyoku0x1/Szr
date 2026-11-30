// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { StdStorage, stdStorage } from "forge-std/StdStorage.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexPositions } from "../src/index/IndexPositions.sol";
import { IndexLiquidityExtension } from "../src/extensions/IndexLiquidityExtension.sol";
import { LiquidityExtension } from "../src/extensions/LiquidityExtension.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ExtensionWorld } from "./V4LiquidityExtension.t.sol";

/// @notice The index extension's events (mutation pass, `docs/specs/index-test-gaps.md`),
/// on the same world as `IndexLiquidityExtension.t.sol`.
contract IndexLiquidityExtensionGapsTest is ExtensionWorld {
    using stdStorage for StdStorage;

    uint128 internal constant UNITS = 100e18;
    uint256 internal constant FAR = type(uint256).max;

    IndexPoolFactory internal indexFactory;
    IndexPositions internal positions;
    IndexLiquidityExtension internal iext;
    IndexPool internal index;
    PoolKey internal key;
    int24 internal lower = TickMath.minUsableTick(60);
    int24 internal upper = TickMath.maxUsableTick(60);

    function setUp() public override {
        super.setUp();
        indexFactory = IndexPoolFactory(
            deployCode(
                "IndexPoolFactory.sol:IndexPoolFactory", abi.encode(locker, makeAddr("cut"))
            )
        );
        positions = IndexPositions(
            payable(deployCode(
                    "IndexPositions.sol:IndexPositions", abi.encode(manager, indexFactory)
                ))
        );
        iext = IndexLiquidityExtension(
            payable(deployCode(
                    "IndexLiquidityExtension.sol:IndexLiquidityExtension",
                    abi.encode(locker, metricFactory, positions, indexFactory)
                ))
        );
        index = _index();
        index.transfer(address(iext), 1e22);
        szr.transfer(address(iext), 1_000e18);
        coin.mint(address(iext), HELD);
        usd.mint(address(iext), HELD);
        key = _pair(address(index), address(szr), 3_000, address(0));
        manager.initialize(key, uint160(1 << 96));
        index.approve(address(provider), FAR);
        index.approve(address(swapper), FAR);
        provider.modifyLiquidity(
            key, IPoolManager.ModifyLiquidityParams(lower, upper, int256(1_000e18), 0), ""
        );
    }

    function _index() internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        bool coinFirst = address(coin) < address(usd);
        list[0] = coinFirst ? address(coin) : address(usd);
        list[1] = coinFirst ? address(usd) : address(coin);
        pool = IndexPool(
            indexFactory.create("Index", "IDX", list, _halves(), 3e15, address(0), 0)
        );
        coin.approve(address(pool), FAR);
        usd.approve(address(pool), FAR);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e24;
        amounts[1] = 1e24;
        pool.start(amounts, 1e24, FAR);
    }

    function _halves() internal pure returns (uint256[] memory weights) {
        weights = new uint256[](2);
        weights[0] = 5e17;
        weights[1] = 5e17;
    }

    function testConstructorRefusesZeroAddresses() public {
        vm.expectRevert(LiquidityExtension.ZeroAddress.selector);
        deployCode(
            "IndexLiquidityExtension.sol:IndexLiquidityExtension",
            abi.encode(locker, metricFactory, address(0), indexFactory)
        );
        vm.expectRevert(LiquidityExtension.ZeroAddress.selector);
        deployCode(
            "IndexLiquidityExtension.sol:IndexLiquidityExtension",
            abi.encode(locker, metricFactory, positions, address(0))
        );
    }

    function testConstructorRefusesPositionsOnAnotherPoolManager() public {
        address other = deployCode(
            "IndexPositions.sol:IndexPositions", abi.encode(makeAddr("manager"), indexFactory)
        );
        vm.expectRevert(IndexLiquidityExtension.InvalidPositions.selector);
        deployCode(
            "IndexLiquidityExtension.sol:IndexLiquidityExtension",
            abi.encode(locker, metricFactory, other, indexFactory)
        );
    }

    /// The pool manager pays ETH here, as the base's swaps take it.
    function testEtherFromThePoolManager() public {
        vm.deal(address(manager), 1);
        vm.prank(address(manager));
        (bool ok,) = address(iext).call{ value: 1 }("");
        assertTrue(ok);
    }

    /// The join approves each token for exactly what the pool takes.
    function testJoinApprovesExactlyWhatItTakes() public {
        uint256[] memory amounts = index.previewJoin(1e21);
        address[] memory list = index.tokens();
        vm.recordLogs();
        iext.joinIndex(address(index), 1e21, _maxes(), FAR);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 at; at < list.length; at++) {
            assertEq(_firstApproval(logs, list[at]), amounts[at], "exact approval");
        }
    }

    function _maxes() internal pure returns (uint256[] memory list) {
        list = new uint256[](2);
        list[0] = FAR;
        list[1] = FAR;
    }

    function _firstApproval(Vm.Log[] memory logs, address token)
        internal
        view
        returns (uint256)
    {
        bytes32 topic = keccak256("Approval(address,address,uint256)");
        bytes32 spender = bytes32(uint256(uint160(address(index))));
        for (uint256 at; at < logs.length; at++) {
            if (logs[at].emitter != token) continue;
            if (logs[at].topics[0] != topic) continue;
            if (logs[at].topics[2] != spender) continue;
            return abi.decode(logs[at].data, (uint256));
        }
        return 0;
    }

    /// Ranges wholly above and wholly below the price cost one currency each, rounded up as
    /// the pool manager rounds it, so the approval covers the cost.
    function testOpensRangesOffThePrice() public {
        uint256 above = iext.openIndexPosition(key, 600, 1200, UNITS, FAR, FAR, FAR);
        uint256 below = iext.openIndexPosition(key, -1200, -600, UNITS, FAR, FAR, FAR);
        (,,,, uint128 one,,) = positions.position(above);
        (,,,, uint128 two,,) = positions.position(below);
        assertEq(one, UNITS);
        assertEq(two, UNITS);
    }

    function testOpenAndDecreaseEmitTheChange() public {
        vm.expectEmit(address(iext));
        emit IndexLiquidityExtension.IndexPositionChanged(1, int256(uint256(UNITS)));
        uint256 id = iext.openIndexPosition(key, lower, upper, UNITS, FAR, FAR, FAR);
        vm.expectEmit(address(iext));
        emit IndexLiquidityExtension.IndexPositionChanged(id, -int256(uint256(UNITS / 2)));
        iext.decreaseIndexPosition(id, UNITS / 2, 0, 0, FAR);
    }

    /// Fees earned in one currency only, so the two amounts differ.
    function testCollectEmitsWhatItPulled() public {
        uint256 id = iext.openIndexPosition(key, lower, upper, UNITS, FAR, FAR, FAR);
        _trade(key, address(index), 1e18);
        uint256 snapshot = vm.snapshotState();
        (uint256 got0, uint256 got1) = iext.collectIndexPosition(id);
        vm.revertToState(snapshot);
        assertTrue(got0 != got1, "a case where the order matters");
        vm.expectEmit(address(iext));
        emit IndexLiquidityExtension.IndexPositionCollected(id, got0, got1);
        iext.collectIndexPosition(id);
    }

    function testHarvestEmitsTheLiquidityRemoved() public {
        uint256 id = iext.openIndexPosition(key, lower, upper, UNITS, FAR, FAR, FAR);
        for (uint256 round; round < 20; round++) {
            (, uint256 got) =
                index.swap(address(coin), address(usd), 5e22, true, 0, address(this), FAR);
            index.swap(address(usd), address(coin), got, true, 0, address(this), FAR);
        }
        uint128 removed = positions.harvestable(id);
        assertGt(removed, 0);
        vm.expectEmit(address(iext));
        emit IndexLiquidityExtension.IndexPositionHarvested(id, removed);
        iext.harvestIndexPosition(id, 0, 0, type(uint128).max, FAR);
    }

    // ---------------------------------------------------------------------------------
    // Hooks (`docs/specs/extension-any-hook.md`)
    // ---------------------------------------------------------------------------------

    function testRegisterHookRefusesTheIndexContractsAndTheBase() public {
        address[8] memory refused = [
            address(positions),
            address(indexFactory),
            address(index),
            address(iext),
            address(backing),
            address(szr),
            address(metricFactory),
            address(locker)
        ];
        for (uint256 at; at < refused.length; at++) {
            vm.expectRevert(LiquidityExtension.InvalidHook.selector);
            iext.registerHook(refused[at]);
        }
        // A plain contract that nothing holds funds in is fine.
        iext.registerHook(address(hook));
        assertTrue(iext.isHook(address(hook)));
    }

    function testIndexExtensionTakesEtherFromARegisteredHookOnly() public {
        vm.deal(address(hook), 2);
        vm.prank(address(hook));
        (bool ok,) = address(iext).call{ value: 1 }("");
        assertFalse(ok, "unregistered");
        iext.registerHook(address(hook));
        vm.prank(address(hook));
        (ok,) = address(iext).call{ value: 1 }("");
        assertTrue(ok, "registered");
        assertEq(address(iext).balance, 1);
    }

    /// A token the extension had none of, which arrives with an exit, is out of reach from
    /// then on, though it was registered while the extension held none.
    function testAnIndexExitConstituentIsRefusedAtCallTime() public {
        vm.startPrank(address(iext));
        coin.transfer(address(1), coin.balanceOf(address(iext)));
        vm.stopPrank();
        assertEq(coin.balanceOf(address(iext)), 0);
        _force(address(coin));
        uint256[] memory zeros = new uint256[](2);
        iext.exitIndex(address(index), 1e21, zeros, new address[](0), FAR);
        assertGt(coin.balanceOf(address(iext)), 0);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        iext.hookCall(address(coin), hex"01020304");
        TestAsset fresh = new TestAsset();
        fresh.mint(address(iext), 1);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        iext.registerHook(address(fresh));
    }

    /// The non-share currency of a position comes back to the extension on a decrease.
    function testAPositionsOtherCurrencyIsRefusedAfterADecrease() public {
        TestAsset other = new TestAsset();
        PoolKey memory pair = _pair(address(index), address(other), 3_000, address(0));
        manager.initialize(pair, uint160(1 << 96));
        _force(address(other));
        other.mint(address(iext), 1e24);
        uint256 id = iext.openIndexPosition(pair, lower, upper, UNITS, FAR, FAR, FAR);
        iext.decreaseIndexPosition(id, UNITS, 0, 0, FAR);
        assertGt(other.balanceOf(address(iext)), 0);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        iext.hookCall(address(other), hex"01020304");
    }

    /// Fees in the non-share currency arrive by a collect, and stay out of reach.
    function testAPositionsOtherCurrencyIsRefusedAfterACollect() public {
        TestAsset other = new TestAsset();
        PoolKey memory pair = _pair(address(index), address(other), 3_000, address(0));
        manager.initialize(pair, uint160(1 << 96));
        _force(address(other));
        other.mint(address(iext), 1e24);
        uint256 id = iext.openIndexPosition(pair, lower, upper, UNITS, FAR, FAR, FAR);
        uint256 before = other.balanceOf(address(iext));
        other.mint(address(this), 1e18);
        other.approve(address(swapper), FAR);
        _trade(pair, address(other), 1e18);
        iext.collectIndexPosition(id);
        assertGt(other.balanceOf(address(iext)), before, "fees came in the other currency");
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        iext.hookCall(address(other), hex"01020304");
    }

    /// Sets `isHook` as if the address had been registered before it held anything.
    function _force(address target) internal {
        stdstore.target(address(iext))
            .sig("isHook(address)")
            .with_key(target)
            .checked_write(true);
    }

    /// Protected addresses are refused at call time too. `isHook` is set directly, as if the
    /// address had been registered before it became what it is.
    function testTheIndexContractsAreRefusedAtCallTime() public {
        address[3] memory targets = [address(index), address(positions), address(indexFactory)];
        for (uint256 at; at < targets.length; at++) {
            stdstore.target(address(iext))
                .sig("isHook(address)")
                .with_key(targets[at])
                .checked_write(true);
            assertTrue(iext.isHook(targets[at]));
            vm.expectRevert(LiquidityExtension.InvalidHook.selector);
            iext.hookCall(targets[at], hex"01020304");
        }
    }
}
