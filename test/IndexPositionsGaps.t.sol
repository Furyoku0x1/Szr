// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { SqrtPriceMath } from "v4-core/libraries/SqrtPriceMath.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexPositions } from "../src/index/IndexPositions.sol";
import { PositionsWorld } from "./IndexPositions.t.sol";

/// A position owner that is a contract with no way to take ETH.
contract NoEtherOwner {
    function run(address target, bytes calldata data) external {
        (bool ok, bytes memory reason) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
    }
}

/// @notice `IndexPositions` rules and events no earlier test held to (mutation pass,
/// `docs/specs/index-test-gaps.md`).
contract IndexPositionsGapsTest is PositionsWorld {
    using PoolIdLibrary for PoolKey;

    function testOpenEmits() public {
        IndexPool share = _share();
        PoolKey memory key = _venue(address(share), _plain(), address(0));
        _fund(alice, key);
        (int24 lower, int24 upper) = _full();
        vm.expectEmit(address(positions));
        emit IndexPositions.Opened(1, alice, PoolId.unwrap(key.toId()));
        _open(alice, key, lower, upper, UNITS);
    }

    function testTransferOwnerEmits() public {
        IndexPool share = _share();
        PoolKey memory key = _venue(address(share), _plain(), address(0));
        _fund(alice, key);
        (int24 lower, int24 upper) = _full();
        uint256 id = _open(alice, key, lower, upper, UNITS);
        vm.expectEmit(address(positions));
        emit IndexPositions.OwnerTransferred(id, bob);
        vm.prank(alice);
        positions.transferOwner(id, bob);
    }

    /// The harvest event reports each currency's amount as the owner received it, on a
    /// range where the two differ.
    function testHarvestEmitsWhatEachCurrencyPaid() public {
        IndexPool one = _share();
        IndexPool two = _share();
        PoolKey memory key = _venue(address(one), address(two), address(0));
        _fund(alice, key);
        uint256 id = _open(alice, key, -600, 1200, UNITS);
        _grow(IndexPool(Currency.unwrap(key.currency0)), 30);
        _grow(IndexPool(Currency.unwrap(key.currency1)), 5);
        address zero = Currency.unwrap(key.currency0);
        address first = Currency.unwrap(key.currency1);
        uint256 had0 = _balance(zero, alice);
        uint256 had1 = _balance(first, alice);
        vm.recordLogs();
        vm.prank(alice);
        uint128 removed = positions.harvest(id, 0, 0, type(uint128).max, FAR);
        (uint128 logged, uint256 paid0, uint256 paid1) = _harvested(vm.getRecordedLogs());
        assertEq(logged, removed, "removed");
        assertEq(paid0, _balance(zero, alice) - had0, "amount0");
        assertEq(paid1, _balance(first, alice) - had1, "amount1");
        assertTrue(paid0 != paid1, "a case where the order matters");
    }

    function _harvested(Vm.Log[] memory logs)
        internal
        view
        returns (uint128 removed, uint256 paid0, uint256 paid1)
    {
        bytes32 topic = IndexPositions.Harvested.selector;
        for (uint256 at; at < logs.length; at++) {
            if (logs[at].emitter != address(positions)) continue;
            if (logs[at].topics[0] != topic) continue;
            return abi.decode(logs[at].data, (uint128, uint256, uint256));
        }
        revert("no Harvested event");
    }

    function _opened() internal returns (PoolKey memory key, uint256 id) {
        IndexPool share = _share();
        key = _venue(address(share), _plain(), address(0));
        _fund(alice, key);
        (int24 lower, int24 upper) = _full();
        id = _open(alice, key, lower, upper, UNITS);
    }

    function testConstructorRefusesZeroAddresses() public {
        vm.expectRevert(IndexPositions.ZeroAddress.selector);
        new IndexPositions(IPoolManager(address(0)), address(factory));
        vm.expectRevert(IndexPositions.ZeroAddress.selector);
        new IndexPositions(manager, address(0));
    }

    function testIncreaseAndDecreaseRefuseAPassedDeadline() public {
        (, uint256 id) = _opened();
        uint256 late = block.timestamp - 1;
        vm.startPrank(alice);
        vm.expectRevert(IndexPositions.DeadlinePassed.selector);
        positions.increase(id, UNITS, FAR, FAR, late);
        vm.expectRevert(IndexPositions.DeadlinePassed.selector);
        positions.decrease(id, UNITS / 2, 0, 0, late);
        vm.stopPrank();
    }

    /// Each currency is bounded by its own figure, currency 1 as well as currency 0.
    function testCurrencyOneHasItsOwnBounds() public {
        (, uint256 id) = _opened();
        vm.startPrank(alice);
        vm.expectRevert(IndexPositions.AboveMaximum.selector);
        positions.increase(id, UNITS, FAR, 1, FAR);
        vm.expectRevert(IndexPositions.BelowMinimum.selector);
        positions.decrease(id, UNITS / 2, 0, FAR, FAR);
        vm.stopPrank();
    }

    /// A harvest that removes nothing still honours a minimum for currency 1.
    function testEmptyHarvestRefusesAMinimumForCurrencyOne() public {
        (, uint256 id) = _opened();
        assertEq(positions.harvestable(id), 0);
        vm.prank(alice);
        vm.expectRevert(IndexPositions.BelowMinimum.selector);
        positions.harvest(id, 0, 1, type(uint128).max, FAR);
    }

    /// No ETH is owed on a token-only pool, so none is sent: an owner that cannot take ETH
    /// still withdraws.
    function testNoEtherCallWhenNoneIsOwed() public {
        (PoolKey memory key, uint256 id) = _opened();
        NoEtherOwner owner = new NoEtherOwner();
        vm.prank(alice);
        positions.transferOwner(id, address(owner));
        owner.run(
            address(positions),
            abi.encodeCall(IndexPositions.decrease, (id, UNITS / 2, 0, 0, FAR))
        );
        assertGt(_balance(Currency.unwrap(key.currency1), address(owner)), 0);
    }

    /// A position with no liquidity left harvests nothing, and its view says so.
    function testEmptyPositionHarvestsNothing() public {
        (PoolKey memory key, uint256 id) = _opened();
        _grow(IndexPool(_shareOf(key)), 5);
        vm.startPrank(alice);
        positions.decrease(id, UNITS, 0, 0, FAR);
        assertEq(positions.harvestable(id), 0);
        assertEq(positions.harvest(id, 0, 0, type(uint128).max, FAR), 0);
        vm.stopPrank();
    }

    function _shareOf(PoolKey memory key) internal view returns (address) {
        address zero = Currency.unwrap(key.currency0);
        return factory.isPool(zero) ? zero : Currency.unwrap(key.currency1);
    }

    /// The removal at a price of one over the full range, worked out from the spec: the
    /// growth fraction `1 - last / now` with `last / now` rounded up, each side's value from
    /// its amount rounded down, and one division rounded down.
    function testHarvestableMatchesTheSpec() public {
        (PoolKey memory key, uint256 id) = _opened();
        IndexPool share = IndexPool(_shareOf(key));
        _grow(share, 7);
        (uint256 last0, uint256 last1) = _lasts(id);
        bool first = Currency.unwrap(key.currency0) == address(share);
        uint256 last = first ? last0 : last1;
        uint256 f = 1e18 - FixedPointMathLib.fullMulDivUp(last, 1e18, share.growthIndex());
        (int24 lower, int24 upper) = _full();
        uint256 v0 = SqrtPriceMath.getAmount0Delta(
            PRICE_ONE, TickMath.getSqrtPriceAtTick(upper), UNITS, false
        );
        uint256 v1 = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(lower), PRICE_ONE, UNITS, false
        );
        uint256 weighted = f * (first ? v0 : v1);
        uint256 expected = FixedPointMathLib.fullMulDiv(UNITS, weighted, (v0 + v1) * 1e18);
        assertGt(expected, 0);
        assertEq(positions.harvestable(id), expected);
    }

    /// Bounds equal to the cost are met.
    function testBoundsAreInclusive() public {
        (PoolKey memory key, uint256 id) = _opened();
        address zero = Currency.unwrap(key.currency0);
        address one = Currency.unwrap(key.currency1);
        uint256 had0 = _balance(zero, alice);
        uint256 had1 = _balance(one, alice);
        uint256 snapshot = vm.snapshotState();
        vm.prank(alice);
        positions.increase(id, UNITS, FAR, FAR, FAR);
        uint256 cost0 = had0 - _balance(zero, alice);
        uint256 cost1 = had1 - _balance(one, alice);
        vm.revertToState(snapshot);
        vm.prank(alice);
        positions.increase(id, UNITS, cost0, cost1, FAR);
    }

    function testDeadlineIsInclusive() public {
        (, uint256 id) = _opened();
        uint256 now_ = block.timestamp;
        vm.startPrank(alice);
        positions.increase(id, UNITS, FAR, FAR, now_);
        positions.decrease(id, UNITS, 0, 0, now_);
        positions.harvest(id, 0, 0, type(uint128).max, now_);
        vm.stopPrank();
    }

    /// Two shares whose baselines differ: each side's growth is measured from its own.
    function testEachShareGrowsFromItsOwnBaseline() public {
        IndexPool first = _share();
        IndexPool second = _share();
        _grow(second, 20);
        PoolKey memory key = _venue(address(first), address(second), address(0));
        _fund(alice, key);
        (int24 lower, int24 upper) = _full();
        uint256 id = _open(alice, key, lower, upper, UNITS);
        (uint256 last0, uint256 last1) = _lasts(id);
        assertTrue(last0 != last1, "different baselines");
        _grow(first, 10);
        _grow(second, 10);
        uint256 f0 = _spec(last0, IndexPool(Currency.unwrap(key.currency0)).growthIndex());
        uint256 f1 = _spec(last1, IndexPool(Currency.unwrap(key.currency1)).growthIndex());
        uint256 v0 = SqrtPriceMath.getAmount0Delta(
            PRICE_ONE, TickMath.getSqrtPriceAtTick(upper), UNITS, false
        );
        uint256 v1 = SqrtPriceMath.getAmount1Delta(
            TickMath.getSqrtPriceAtTick(lower), PRICE_ONE, UNITS, false
        );
        uint256 expected =
            FixedPointMathLib.fullMulDiv(UNITS, f0 * v0 + f1 * v1, (v0 + v1) * 1e18);
        assertEq(positions.harvestable(id), expected);
    }

    function _spec(uint256 last, uint256 current) internal pure returns (uint256) {
        if (current <= last) return 0;
        return 1e18 - FixedPointMathLib.fullMulDivUp(last, 1e18, current);
    }
}
