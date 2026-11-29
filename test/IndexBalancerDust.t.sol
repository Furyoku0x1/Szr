// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev L-4, measured only: a venue stuffed with dust positions across the range a cycle
/// trades through, and the gas of one try and of a whole failing call against the
/// recommended `hookGas` of 5,200,000. Recorded, not a gate. Since `MIN_SPACING` a venue's
/// spacing is at least 10, which bounds how many ticks fit in the path; a spacing-1 venue
/// stuffed as the review's was can no longer be listed.
contract IndexBalancerDustTest is BalancerWorld {
    address internal token;
    address internal unit;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
    }

    /// A pool with the token 5% cheap against a venue of tick spacing `spacing` holding
    /// `ticks` initialised ticks of dust between its price and the pool's.
    function _stuffed(uint256 ticks, uint256 minimumProfit, int24 spacing)
        internal
        returns (IndexPool pool)
    {
        pool = _stuffedPool(ticks, spacing);
        _attach(pool, unit, token, _key(spacing), 1e15, minimumProfit);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
    }

    function _stuffedPool(uint256 ticks, int24 spacing) internal returns (IndexPool pool) {
        address[] memory list = new address[](2);
        (list[0], list[1]) = token < unit ? (token, unit) : (unit, token);
        pool = _create(list, _equal(2), FEE, address(balancer), 5_200_000);
        IndexToken(token).approve(address(pool), type(uint256).max);
        IndexToken(unit).approve(address(pool), type(uint256).max);
        PoolKey memory key = _key(spacing);
        uint256 price = 1.05e18;
        uint256 ratio = token < unit ? price : 1e36 / price;
        manager.initialize(key, uint160(_sqrt(ratio)));
        int24 top = TickMath.maxUsableTick(spacing);
        provider.modifyLiquidity(
            key, IPoolManager.ModifyLiquidityParams(-top, top, 1e22, 0), ""
        );
        // The cycle sells the token there, from about tick 488 towards 240 (or the
        // reverse): each dust position adds two initialised ticks inside that path.
        for (uint256 index; index < ticks / 2; index++) {
            int24 at = (478 - int24(int256(index)) * 2 * spacing) / spacing * spacing;
            if (token > unit) at = -at - spacing;
            provider.modifyLiquidity(
                key, IPoolManager.ModifyLiquidityParams(at, at + spacing, 1e3, 0), ""
            );
        }
    }

    function _key(int24 spacing) internal view returns (PoolKey memory) {
        (address a, address b) = token < unit ? (token, unit) : (unit, token);
        return PoolKey(Currency.wrap(a), Currency.wrap(b), 3000, spacing, IHooks(address(0)));
    }

    function _sqrt(uint256 ratio) internal pure returns (uint256 z) {
        uint256 x = ratio * (1 << 96) / 1e18 * (1 << 96);
        z = x;
        uint256 y = (x + 1) / 2;
        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }

    function testDustGas() public {
        // At spacing 10 the path of about 250 ticks holds at most 24 initialised ticks.
        uint256[4] memory counts = [uint256(0), 10, 18, 24];
        console.log("ticks, one try (gas), whole failing call (gas), failing as hook call");
        for (uint256 run; run < 4; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _stuffed(counts[run], 0, 10);
            uint256 before = gasleft();
            uint256 profit = balancer.balance(address(pool), token, unit);
            uint256 one = before - gasleft();
            vm.revertToState(snapshot);
            // Every try runs the whole cycle and fails at its last step, the donation.
            pool = _stuffed(counts[run], 0, 10);
            vm.mockCallRevert(
                address(pool), abi.encodeWithSelector(IndexPool.donate.selector), "no"
            );
            before = gasleft();
            balancer.balance(address(pool), token, unit);
            uint256 failing = before - gasleft();
            // The same as the pool makes it, with exactly the allowance.
            vm.prank(address(pool));
            before = gasleft();
            balancer.beforeSwap{ gas: 5_200_000 }(address(this), token, unit);
            uint256 capped = before - gasleft();
            console.log(counts[run], one, failing);
            console.log("  ", capped, profit);
            vm.clearMockedCalls();
            vm.revertToState(snapshot);
        }
    }

    /// The gas of one sizing, everything cold: a deep venue, and ones with 10 and 24 dust
    /// ticks, where the walk stops at its step cap (the same gas for both). Recorded only.
    function testSizingGas() public {
        uint256[3] memory counts = [uint256(0), 10, 24];
        for (uint256 run; run < 3; run++) {
            uint256 snapshot = vm.snapshotState();
            IndexPool pool = _stuffed(counts[run], 0, 10);
            (Cycle memory cycle,) = balancer.plan(address(pool), token, unit);
            vm.cool(address(manager));
            vm.cool(address(balancer.sizer()));
            vm.cool(address(pool));
            uint256 before = gasleft();
            (uint256 amount, uint256 predicted,) = balancer.sizer().size(cycle);
            uint256 used = before - gasleft();
            console.log("ticks, one sizing (gas)", counts[run], used);
            console.log("  size, predicted", amount, predicted);
            vm.revertToState(snapshot);
        }
    }

    /// The review's stuffed venue, 300 dust ticks on spacing 1, cannot be listed.
    function testStuffedVenueCannotBeListed() public {
        IndexPool pool = _stuffedPool(300, 1);
        settings.setUnit(address(pool), unit);
        vm.expectRevert(IndexBalancerState.SpacingTooSmall.selector);
        settings.setRoutes(address(pool), token, _routes(_key(1)));
    }
}
