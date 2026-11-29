// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { ReferenceWorld } from "./ArbitrageReference.t.sol";
import { ArbitrageReference } from "./utils/ArbitrageReference.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev P6 in SZR's market: Core as a venue (it redeems at NAV, rounding as `_redeem` does)
/// and the three-leg cycle through a connecting pool.
contract ArbitrageReferenceSzrTest is ReferenceWorld {
    /// A pool below NAV: the hook buys SZR in it with borrowed WETH and redeems just enough
    /// at Core to repay. The cost of `x` WETH is `ceil(x * supply / backing)` SZR.
    function testFuzzCoreAgainstMainPool(uint256 ratio, uint256 swapSeed) public {
        (uint256 captured, uint256 optimum) = _coreCase(ratio, swapSeed);
        if (optimum == 0) return;
        _assertNear(captured, optimum, "Core and the main pool");
    }

    function testSweepCore() public {
        uint256 ran;
        uint256 worst = 1000;
        uint256 top;
        for (uint256 seed; seed < 30; seed++) {
            uint256 snapshot = vm.snapshotState();
            (uint256 captured, uint256 optimum) = _coreCase(seed * 37 + 1, seed * 101);
            vm.revertToState(snapshot);
            if (optimum == 0) continue;
            ran++;
            uint256 per = captured * 1000 / optimum;
            if (per < worst) worst = per;
            if (per < 950) console2.log("core seed under 95%", seed, per);
            if (per > top) top = per;
        }
        console2.log("Core cases measured", ran, "worst per mille", worst);
        console2.log("best per mille", top);
        assertLe(top, 1005, "the reference is not an upper bound");
        assertGt(ran, 15, "the sweep measured gaps");
        assertGe(worst, 950, "P6 Core");
    }

    function _coreCase(uint256 ratio, uint256 swapSeed)
        internal
        returns (uint256 captured, uint256 optimum)
    {
        // The only venue is Core: the USD pool and its connector are not searched.
        _untrack(usdPool);
        _poolAtNavRatio(bound(ratio, 0.1e18, 0.97e18));
        // Optionally a hookless trade first, so the pool's depth and price are not the
        // untouched genesis ones.
        uint256 amount = bound(swapSeed, 0, 200_000e18);
        if (amount != 0) _trade(mainPool, address(backing), amount);
        ArbitrageReference.Leg[] memory legs = new ArbitrageReference.Leg[](1);
        legs[0] = ArbitrageReference.legOf(manager, mainPool, address(backing));
        (, optimum) = ArbitrageReference.best(legs, core.activeSupply(), core.backingAmount());
        // Under a hundred times the minimum (10 SZR) the hook rightly lets a gap be.
        if (optimum < 1_000e18) return (0, 0);
        vm.recordLogs();
        _coolWorld(address(0));
        hook.arb(_id(mainPool));
        captured = _retired(vm.getRecordedLogs());
    }

    /// The cycle through a connector: the swapped pool, the connecting pool, and the main
    /// pool, in whichever direction pays. Core is far below the pools here and not used.
    function testFuzzThroughConnector(
        bool below,
        bool buyPartner,
        uint256 poolFee,
        uint256 routeFee,
        uint256 poolUnits,
        uint256 routeUnits,
        uint256 movePips
    ) public {
        (uint256 captured, uint256 optimum) = _routeCase(
            below, buyPartner, poolFee, routeFee, poolUnits, routeUnits, movePips
        );
        if (optimum == 0) return;
        _assertNear(captured, optimum, "through a connector");
    }

    function testSweepThroughConnector() public {
        uint256 ran;
        uint256 worst = 1000;
        uint256 top;
        for (uint256 seed; seed < 30; seed++) {
            uint256 snapshot = vm.snapshotState();
            (uint256 captured, uint256 optimum) = _routeCase(
                seed % 2 == 0,
                seed % 3 == 0,
                uint256(keccak256(abi.encode(seed, 1))),
                uint256(keccak256(abi.encode(seed, 2))),
                uint256(keccak256(abi.encode(seed, 3))),
                uint256(keccak256(abi.encode(seed, 4))),
                uint256(keccak256(abi.encode(seed, 5)))
            );
            vm.revertToState(snapshot);
            if (optimum == 0) continue;
            ran++;
            uint256 per = captured * 1000 / optimum;
            if (per < worst) worst = per;
            if (per < 950) console2.log("route seed under 95%", seed, per);
            if (per > top) top = per;
        }
        // Not asserted: the hook may also close gaps this one reference does not name.
        console2.log("connector cases measured", ran, "worst per mille", worst);
        console2.log("best per mille", top);
        assertGt(ran, 10, "the sweep measured gaps");
        assertGe(worst, 950, "P6 connector");
    }

    function _routeCase(
        bool below,
        bool buyPartner,
        uint256 poolFee,
        uint256 routeFee,
        uint256 poolUnits,
        uint256 routeUnits,
        uint256 movePips
    ) internal returns (uint256 captured, uint256 optimum) {
        poolUnits = bound(poolUnits, 300_000e18, 5_000_000e18);
        routeUnits = bound(routeUnits, 5_000_000e18, 50_000_000e18);
        movePips = bound(movePips, 3_000, 300_000);
        TestAsset partner = _coin(below);
        PoolKey memory pool = _partnerPools(
            partner,
            uint24(bound(poolFee, 100, 10_000)),
            uint24(bound(routeFee, 100, 10_000)),
            poolUnits,
            routeUnits
        );
        _szrOff();
        _trade(pool, buyPartner ? address(szr) : address(partner), poolUnits * movePips / 1e6);
        optimum = _routeOptimum(pool, partner);
        _szrOn();
        // Under a hundred times the minimum (10 SZR) the hook rightly lets a gap be.
        if (optimum < 1_000e18) return (0, 0);
        vm.recordLogs();
        _coolWorld(address(partner));
        hook.arb(_id(pool));
        captured = _retired(vm.getRecordedLogs());
    }

    /// A new partner token with its hooked SZR pool and the WETH pool that connects it.
    function _partnerPools(
        TestAsset partner,
        uint24 poolFee,
        uint24 routeFee,
        uint256 poolUnits,
        uint256 routeUnits
    ) internal returns (PoolKey memory pool) {
        backing.mint(address(this), 60_000_000e18);
        pool = _register(address(partner), poolFee, uint160(1 << 96));
        _provide(pool, poolUnits);
        bool wethFirst = address(backing) < address(partner);
        PoolKey memory route = PoolKey(
            Currency.wrap(wethFirst ? address(backing) : address(partner)),
            Currency.wrap(wethFirst ? address(partner) : address(backing)),
            routeFee,
            60,
            IHooks(address(0))
        );
        manager.initialize(route, uint160(1 << 96));
        _provide(route, routeUnits);
        locker.registerRoute(route);
        hook.setConnector(1, route, true);
        routeKey = route;
    }

    PoolKey internal routeKey;

    /// SZR out of the pool, through the connector to WETH and back into SZR at the main
    /// pool, or the same the other way round.
    function _routeOptimum(PoolKey memory pool, TestAsset partner)
        internal
        view
        returns (uint256 optimum)
    {
        ArbitrageReference.Leg[] memory legs = new ArbitrageReference.Leg[](3);
        legs[0] = ArbitrageReference.legOf(manager, pool, address(szr));
        legs[1] = ArbitrageReference.legOf(manager, routeKey, address(partner));
        legs[2] = ArbitrageReference.legOf(manager, mainPool, address(backing));
        (, uint256 forward) = ArbitrageReference.best(legs);
        legs[0] = ArbitrageReference.legOf(manager, mainPool, address(szr));
        legs[1] = ArbitrageReference.legOf(manager, routeKey, address(backing));
        legs[2] = ArbitrageReference.legOf(manager, pool, address(partner));
        (, uint256 backward) = ArbitrageReference.best(legs);
        optimum = forward > backward ? forward : backward;
    }
}
