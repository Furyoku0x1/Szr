// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { GreedyAsset, HostileMetric, ShortAsset } from "./SzrTreasuryRoutes.t.sol";
import { FakePools, PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { MockMetricPool } from "./utils/metric/MockMetricPool.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev Venues that lie, and code that runs mid-hop, ported from `SzrTreasuryRoutes.t.sol`.
/// A lying pools contract is given to a second treasury's constructor, answering
/// `protocol()` and `liquidity()` as the real one would, in place of `vm.etch` on a pool.
/// Of the allowance tests, only those with a pools contract that pulls less than approved
/// (`test_aFakePoolsThatPullsLessThanApprovedLeavesNoAllowance` and the fuzz test
/// `testFuzz_aPoolsThatPullsLessLeavesNoAllowance`) would catch a missing reset to zero: an
/// honest swap spends the whole approval, leaving zero either way.
contract SzrPoolsTreasuryHostileTest is PoolsTreasuryWorld {
    address internal constant KNOWN = address(0x5EA2E);

    FakePools internal fake;
    SzrPoolsTreasury internal liar;

    function setUp() public override {
        super.setUp();
        fake = new FakePools(ISzrLiquidity(address(locker)), KNOWN);
        liar = _make(ITreasuryPools(address(fake)));
        backing.mint(address(fake), 1_000e18);
        usdg.mint(address(fake), 1_000e18);
    }

    function _one(address out) internal pure returns (TreasuryPoolsRoutes.Hop[] memory) {
        return _route(_indexHop(KNOWN, out));
    }

    function test_aFakePoolsThatPaysNothingReverts() public {
        fake.aim(1, address(0), "");
        coin.mint(address(liar), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.BelowMinimum.selector);
        liar.back(address(coin), 10e18, _one(address(backing)), 1, FAR);
        assertEq(coin.balanceOf(address(liar)), 10e18);
    }

    function test_aFakePoolsThatReportsMoreThanItPaidRevertsShortDelivery() public {
        fake.aim(5, address(0), "");
        coin.mint(address(liar), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.ShortDelivery.selector);
        liar.back(address(coin), 10e18, _one(address(usdg)), 1, FAR);
    }

    function test_aTokenThatDeliversLessThanReportedRevertsShortDelivery() public {
        ShortAsset short = new ShortAsset();
        short.mint(address(fake), 100e18);
        short.setShort(true);
        coin.mint(address(liar), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.ShortDelivery.selector);
        liar.back(address(coin), 10e18, _one(address(short)), 1, FAR);
    }

    function test_aFakePoolsPullingMoreThanApprovedRevertsOnTheAllowance() public {
        fake.aim(2, address(0), "");
        coin.mint(address(liar), 100e18);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        liar.back(address(coin), 10e18, _one(address(usdg)), 1, FAR);
    }

    function test_aFakePoolsThatPullsLessThanApprovedLeavesNoAllowance() public {
        fake.aim(4, address(0), "");
        coin.mint(address(liar), 100e18);
        liar.back(address(coin), 10e18, _one(address(backing)), 1, FAR);
        assertEq(coin.allowance(address(liar), address(fake)), 0);
        assertEq(coin.balanceOf(address(liar)), 90e18 + 1, "spent what it was pulled");
    }

    function test_aTokenThatTakesMoreThanTheHopWasGivenIsCaught() public {
        GreedyAsset greedy = new GreedyAsset();
        greedy.mint(address(liar), 100e18);
        vm.expectRevert(TreasuryPoolsRoutes.Overspent.selector);
        liar.back(address(greedy), 10e18, _one(address(usdg)), 1, FAR);
    }

    function test_unknownSharesOfTheFakeRevertUnknownPool() public {
        coin.mint(address(liar), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        liar.back(
            address(coin), 10e18, _route(_indexHop(address(usdg), address(backing))), 0, FAR
        );
    }

    /// Every entry point of the liar, made while a call into the fake is open.
    function _calls() internal view returns (bytes[5] memory calls) {
        TreasuryPoolsRoutes.Hop[] memory empty = _empty();
        address[] memory none = new address[](0);
        calls = [
            abi.encodeCall(liar.back, (address(backing), 1, empty, 0, FAR)),
            abi.encodeCall(liar.retire, (address(szrToken), 1, empty, 0, FAR)),
            abi.encodeCall(liar.collectIndex, (1, none)),
            abi.encodeCall(liar.claimIndex, (address(coin))),
            abi.encodeCall(liar.exitIndex, (1, 1, new uint256[](2), none, FAR))
        ];
    }

    function test_aPoolsContractThatReentersReverts() public {
        coin.mint(address(liar), 10e18);
        bytes[5] memory calls = _calls();
        for (uint256 index; index < calls.length; index++) {
            fake.aim(3, address(liar), calls[index]);
            vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
            liar.back(address(coin), 10e18, _one(address(usdg)), 0, FAR);
            vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
            liar.collectIndex(1, new address[](0));
            vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
            liar.claimIndex(address(coin));
            vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
            liar.exitIndex(1, 1, new uint256[](2), new address[](0), FAR);
        }
    }

    function test_aMetricVenueThatReentersReverts() public {
        coin.mint(address(treasury), 10e18);
        HostileMetric hostile = new HostileMetric(address(coin), address(backing));
        metricFactory.register(address(hostile));
        hostile.aim(
            address(treasury), abi.encodeCall(treasury.collectIndex, (1, new address[](0)))
        );
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        treasury.back(
            address(coin), 10e18, _route(_metricHop(address(hostile), address(backing))), 0, FAR
        );
    }

    function test_aMetricPoolAskingForMoreThanTheHopWasGivenReverts() public {
        MockMetricPool metric = _metricPool(address(coin), address(backing));
        metric.setMode(3, 1);
        coin.mint(address(treasury), 100e18);
        vm.expectRevert(TreasuryPoolsRoutes.Overspent.selector);
        treasury.back(
            address(coin), 99e18, _route(_metricHop(address(metric), address(backing))), 0, FAR
        );
        assertEq(coin.balanceOf(address(treasury)), 100e18);
    }

    function test_aMetricCallbackFromAnyPoolButTheOneCalledReverts() public {
        MockMetricPool other = _metricPool(address(coin), address(backing));
        HostileMetric hostile = new HostileMetric(address(coin), address(backing));
        metricFactory.register(address(hostile));
        hostile.aim(address(other), abi.encodeCall(other.poke, (address(treasury))));
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.NotPool.selector);
        treasury.back(
            address(coin), 10e18, _route(_metricHop(address(hostile), address(backing))), 0, FAR
        );
    }

    function test_unknownMetricPoolsAndAmountsAboveTheMaximumRevert() public {
        HostileMetric hostile = new HostileMetric(address(coin), address(backing));
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.UnknownPool.selector);
        treasury.back(
            address(coin), 10e18, _route(_metricHop(address(hostile), address(backing))), 0, FAR
        );
        PoolKey memory pool = _v4Pool(address(backing), address(coin));
        vm.expectRevert(TreasuryPoolsRoutes.AboveMaximum.selector);
        treasury.back(address(coin), 1 << 255, _route(_v4Hop(pool, address(backing))), 0, FAR);
        (, address share) = _indexPool(address(coin), address(backing));
        vm.expectRevert(TreasuryPoolsRoutes.AboveMaximum.selector);
        treasury.back(
            address(coin),
            uint256(type(uint128).max) + 1,
            _route(_indexHop(share, address(backing))),
            0,
            FAR
        );
    }

    // ---------------------------------------------------------------- payouts mid-hop

    /// Swaps on a pool of usdg and WETH until the pools owe the treasury a cut of WETH.
    function _owing() internal returns (uint256 cut) {
        (uint256 id,) = _indexPool(address(usdg), address(backing));
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        for (uint256 index; index < 4; index++) {
            steps[0] = IndexPools.Step(id, address(usdg), address(backing), 1_000e18, true, 0);
            pools.swap(steps, address(this), FAR);
            steps[0] = IndexPools.Step(id, address(backing), address(usdg), 1_000e18, true, 0);
            pools.swap(steps, address(this), FAR);
        }
        cut = pools.owed(address(backing));
        assertGt(cut, 0);
    }

    function _payoutV4Pool() internal returns (PoolKey memory key) {
        address hook = address(uint160(0xB00B << 144 | 0x80));
        deployCodeTo(
            "PoolsTreasuryWorld.sol:PayoutPoolsV4Hook",
            abi.encode(pools, address(backing)),
            hook
        );
        (address low, address high) = _sorted(address(coin), address(backing));
        key = PoolKey(Currency.wrap(low), Currency.wrap(high), 3_000, 60, IHooks(hook));
        manager.initialize(key, uint160(1 << 96));
        provider.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams(
                TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(10_000e18), 0
            ),
            ""
        );
    }

    /// The venue pays the treasury's pending cut mid-hop. The cut must not make a route that
    /// delivered too little look good, and when the route is good it stays uncounted. The
    /// test also checks that the payout really happened (`owed` is zero and the treasury holds
    /// the cut), so it cannot pass on a payout that never ran.
    function _assertCutIsNotOutput(TreasuryPoolsRoutes.Hop[] memory route, uint256 cut)
        internal
    {
        coin.mint(address(treasury), 20e18);
        vm.expectRevert(TreasuryPoolsRoutes.BelowMinimum.selector);
        treasury.back(address(coin), 10e18, route, 10e18, FAR);
        (uint256 backed, uint256 fee) = treasury.back(address(coin), 10e18, route, 9e18, FAR);
        assertLt(backed + fee, 10e18, "less than the input, with the cut not counted");
        assertEq(pools.owed(address(backing)), 0, "the payout ran");
        assertEq(backing.balanceOf(address(treasury)), cut, "the payout stays here");
        assertEq(coin.balanceOf(address(treasury)), 10e18);
    }

    function test_aV4HooksPayoutOfTheCutIsNotCounted() public {
        uint256 cut = _owing();
        PoolKey memory key = _payoutV4Pool();
        _assertCutIsNotOutput(_route(_v4Hop(key, address(backing))), cut);
    }

    function test_aPoolsHooksPayoutOfTheCutIsNotCounted() public {
        uint256 cut = _owing();
        address hook = deployCode(
            "PoolsTreasuryWorld.sol:PayoutPoolsHook", abi.encode(pools, address(backing))
        );
        (, address share) = _indexPool(address(coin), address(backing), hook);
        _assertCutIsNotOutput(_route(_indexHop(share, address(backing))), cut);
    }

    function test_aMetricPoolsPayoutOfTheCutIsNotCounted() public {
        uint256 cut = _owing();
        HostileMetric hostile = new HostileMetric(address(coin), address(backing));
        metricFactory.register(address(hostile));
        hostile.aim(address(pools), abi.encodeCall(pools.payProtocol, (address(backing))));
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.BelowMinimum.selector);
        treasury.back(
            address(coin),
            10e18,
            _route(_metricHop(address(hostile), address(backing))),
            cut,
            FAR
        );
    }
}
