// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FakePools, PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { MockMetricPool } from "./utils/metric/MockMetricPool.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev After any `back` or `retire`, the treasury's allowance to the pools contract is zero
/// and no hop spent more than it was given, over random amounts and route shapes, on the real
/// pools and on a pools contract that pulls less than approved.
contract SzrPoolsTreasuryFuzzTest is PoolsTreasuryWorld {
    uint256 internal constant EXTRA = 7e18;

    address internal coinUsdg;
    address internal usdgWeth;
    address internal usdgSzr;
    PoolKey internal v4UsdgWeth;
    MockMetricPool internal metricCoinUsdg;

    function setUp() public override {
        super.setUp();
        (, coinUsdg) = _indexPool(address(coin), address(usdg));
        (, usdgWeth) = _indexPool(address(usdg), address(backing));
        v4UsdgWeth = _v4Pool(address(usdg), address(backing));
        metricCoinUsdg = _metricPool(address(coin), address(usdg));
        (address low, address high) = _sorted(address(usdg), address(szrToken));
        szrToken.approve(address(pools), type(uint256).max);
        uint256 id = pools.create("S", "S", _list(low, high), _halves(), FEE, address(0));
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 50_000e18;
        amounts[1] = 50_000e18;
        pools.start(id, amounts, 1e24, FAR);
        usdgSzr = pools.pool(id).share;
    }

    /// Coin to WETH (or to SZR): index then index, index then v4, Metric then index.
    function _routeOf(uint256 kind, bool toSzr)
        internal
        view
        returns (TreasuryPoolsRoutes.Hop[] memory)
    {
        if (toSzr) {
            return
                _route(
                    _indexHop(coinUsdg, address(usdg)), _indexHop(usdgSzr, address(szrToken))
                );
        }
        if (kind == 0) {
            return
                _route(
                    _indexHop(coinUsdg, address(usdg)), _indexHop(usdgWeth, address(backing))
                );
        }
        if (kind == 1) {
            return
                _route(_indexHop(coinUsdg, address(usdg)), _v4Hop(v4UsdgWeth, address(backing)));
        }
        return _route(
            _metricHop(address(metricCoinUsdg), address(usdg)),
            _indexHop(usdgWeth, address(backing))
        );
    }

    function testFuzz_noAllowanceIsLeftAndNoHopSpendsMoreThanGiven(
        uint256 amount,
        uint8 kind,
        bool toSzr
    ) public {
        amount = bound(amount, 1e18, 5_000e18);
        coin.mint(address(treasury), amount + EXTRA);
        TreasuryPoolsRoutes.Hop[] memory route = _routeOf(kind % 3, toSzr);
        if (toSzr) treasury.retire(address(coin), amount, route, 1, FAR);
        else treasury.back(address(coin), amount, route, 1, FAR);
        assertEq(coin.balanceOf(address(treasury)), EXTRA, "spent exactly what it was given");
        assertEq(usdg.balanceOf(address(treasury)), 0, "the middle token was all spent");
        assertEq(coin.allowance(address(treasury), address(pools)), 0);
        assertEq(usdg.allowance(address(treasury), address(pools)), 0);
        assertEq(backing.balanceOf(address(treasury)), 0);
        assertEq(szrToken.balanceOf(address(treasury)), 0);
    }

    function testFuzz_aPoolsThatPullsLessLeavesNoAllowance(uint256 amount, bool less) public {
        amount = bound(amount, 2, 1_000e18);
        address known = address(0x5EA2E);
        FakePools fake = new FakePools(ISzrLiquidity(address(locker)), known);
        SzrPoolsTreasury liar = _make(ITreasuryPools(address(fake)));
        fake.aim(less ? 4 : 0, address(0), "");
        backing.mint(address(fake), amount);
        coin.mint(address(liar), amount + EXTRA);
        liar.back(address(coin), amount, _route(_indexHop(known, address(backing))), 1, FAR);
        assertEq(coin.allowance(address(liar), address(fake)), 0);
        assertGe(coin.balanceOf(address(liar)), EXTRA, "never more than given");
    }
}
