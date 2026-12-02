// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolSwapTest } from "v4-core/test/PoolSwapTest.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { Cycle, IndexSizer } from "../src/index/IndexSizer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";
import { MockBinPool } from "./utils/metric/MockBinPool.sol";

/// @dev The thin-venue attack cases of `docs/specs/index-venue-choice.md`, as measurements.
/// Each case builds a world without the attack and the same world with it, runs one hooked
/// swap in each, and logs one `THIN` line: the `Balanced` profit of the swap's runs, whether
/// the pair was set aside, and the hook's gas (the hooked swap less the same swap on a twin
/// pool with no hook, the main accounts cooled first; in a probe `vm.cool` did not cool a
/// slot written earlier in the test, so storage the setup wrote reads warm and the figure is
/// likely under what the swap costs on chain). Only the world is asserted; the outcome is
/// the log line, unless `EXPECT_FIXED` is set.
/// Everything is driven through the pool's swap and read from events, `benched` and raw v4
/// state, so the file runs unchanged on a balancer that chooses venues another way.
contract IndexBalancerThinVenueTest is BalancerWorld {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// Set true to hold a build to the prototype's bar: in every case the attacked swap
    /// captures at least 95% of the baseline's and nothing is set aside.
    bool internal constant EXPECT_FIXED = true;

    uint256 internal constant SWAP = 1e18;
    int24 internal constant SPACING = 10;
    /// A whole-range position this small trades no more than the walk's 16-wei shave.
    /// At 1e12 a dust cycle runs first and the swap's second run uses the honest venue.
    uint128 internal constant WHOLE_DUST = 100;
    /// Per rung of a ladder: one that pays a dust cycle, and one of about a wei a rung.
    uint128 internal constant PAYING_DUST = 1e10;
    uint128 internal constant WEI_DUST = 2000;
    uint256 internal constant PAYING_RUNGS = 40;
    uint256 internal constant GAS_RUNGS = 100;
    uint256 internal constant EDGE_RUNGS = 9;
    uint256 internal constant LADDER_RUNGS = 15;

    struct Outcome {
        uint256 profit;
        uint256 aside;
        uint256 gas;
    }

    address internal a;
    address internal b;
    address internal u;
    IndexPool internal pool;
    IndexPool internal twin;
    PoolKey internal honestA;
    PoolKey internal honestB;

    /// A and B in the pool, the unit outside it and above both, so every venue has its token
    /// as currency0: selling `take` moves a venue's price down, buying `pay` moves it up.
    function setUp() public override {
        super.setUp();
        address[] memory list = _tokens(_same(18, 3));
        _ready(list);
        (a, b, u) = (list[0], list[1], list[2]);
        address[] memory pair = new address[](2);
        (pair[0], pair[1]) = (a, b);
        pool = _hooked(pair, _equal(2), _amounts(1000e18, 1000e18));
        twin = _create(pair, _equal(2), FEE, address(0), 0);
        IndexToken(a).approve(address(twin), type(uint256).max);
        IndexToken(b).approve(address(twin), type(uint256).max);
        twin.start(_amounts(1000e18, 1000e18), 1e24, FAR);
    }

    /// A new pool of A and B whose hook gives every try a full try's gas, for the tests of
    /// a Metric venue's refusal: it is set aside only on a try given `FULL_TRY_GAS`.
    function _fullPool() internal {
        address[] memory pair = new address[](2);
        (pair[0], pair[1]) = (a, b);
        pool = _hookedAt(FULL_HOOK_GAS, pair, _equal(2), _amounts(1000e18, 1000e18));
    }

    // ------------------------------------------------------------------ cases

    /// 1. A second venue for A with dust liquidity, priced better than the honest one.
    function testCase1ThinBestPrice() public {
        Outcome memory base = _baseline();
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thin = _thinWhole(a, 1.1e18, WHOLE_DUST);
        assertGt(_venuePrice(thin, a), _venuePrice(honestA, a), "the thin venue bids more");
        assertGt(manager.getLiquidity(thin.toId()), 0, "the thin venue has a price");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _report(1, "thin-best", base, _measure(), false);
        _again(1, again);
    }

    /// 2. A narrow position of more liquidity than the honest venue's, its range ending a
    /// few wei of price below the current one, so it trades almost nothing.
    function testCase2FakeDepth() public {
        Outcome memory base = _baseline();
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thin =
            PoolKey(Currency.wrap(a), Currency.wrap(u), 500, SPACING, IHooks(address(0)));
        int24 edge = _floor(TickMath.getTickAtSqrtPrice(_root(1.1e18)));
        manager.initialize(thin, TickMath.getSqrtPriceAtTick(edge) + 1000);
        _add(thin, edge, edge + 2 * SPACING, 10 * DEEP);
        assertGt(
            manager.getLiquidity(thin.toId()),
            manager.getLiquidity(honestA.toId()),
            "more liquidity in range than the honest venue"
        );
        assertGt(_venuePrice(thin, a), _venuePrice(honestA, a), "the thin venue bids more");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _report(2, "fake-depth", base, _measure(), false);
        _again(2, again);
    }

    /// 3. A ladder of dust positions on consecutive spacings below the price: the walk stops
    /// at its step cap with a dust size that pays.
    function testCase3DustLadderPaying() public {
        Outcome memory base = _baseline();
        _honest();
        PoolKey memory thin = _bare(a, 1.1e18, 500);
        _ladder(thin, PAYING_RUNGS, PAYING_DUST, true);
        assertEq(_initialised(thin, PAYING_RUNGS + 1, true), PAYING_RUNGS + 1, "the rungs");
        assertGt(_venuePrice(thin, a), _venuePrice(honestA, a), "the thin venue bids more");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _report(3, "ladder-paying", base, _measure(), false);
    }

    /// 4. As 3, about a wei a rung, so the walk's size shaves to zero and the fallback sizes
    /// run, priced far enough up that hundreds of rungs sit inside the cycle's price limit.
    /// From about 25 rungs a fallback size runs out of its share of the hook's 3M gas.
    function testCase4DustLadderGasShaped() public {
        Outcome memory base = _baseline();
        _honest();
        PoolKey memory thin = _bare(a, 2e18, 500);
        int24 far = _ladder(thin, GAS_RUNGS, WEI_DUST, true);
        assertEq(_initialised(thin, GAS_RUNGS + 1, true), GAS_RUNGS + 1, "the rungs");
        // The cycle's limit on the thin venue sits near the pool's own price, 1: every rung
        // above that is inside it.
        assertGt(TickMath.getSqrtPriceAtTick(far), _root(1.02e18), "rungs inside the limit");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        Outcome memory hit = _measure();
        console2.log(string.concat("THIN-EXTRA case=4 rungs=", vm.toString(GAS_RUNGS)));
        _report(4, "ladder-gas", base, hit, false);
    }

    /// 5. A thin venue of A pushed down by a trade, so that the quoted gap is widest the
    /// wrong way round: A looks dear in the pool, though the honest venues say it is cheap.
    function testCase5WrongWayRound() public {
        Outcome memory base = _baseline();
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thin = _thinWhole(a, 1e18, WHOLE_DUST);
        _pushTo(thin, _root(0.8e18));
        uint256 poolA = _poolPrice(pool, a, b);
        uint256 keep = 997e15;
        // Right way: A sold on its honest venue, the units buy B, B buys A in the pool.
        uint256 right = FixedPointMathLib.fullMulDiv(
            _venuePrice(honestA, a) * keep / 1e18, keep, _venuePrice(honestB, b)
        );
        right = FixedPointMathLib.fullMulDiv(right, 1e18, poolA);
        // Wrong way: B sold on its venue, the units buy A on the thin one, A buys B.
        uint256 wrong = FixedPointMathLib.fullMulDiv(
            _venuePrice(honestB, b) * keep / 1e18, 9995e14, _venuePrice(thin, a)
        );
        wrong = FixedPointMathLib.fullMulDiv(wrong, poolA, 1e18);
        assertGt(right, 1e18, "a real gap the right way");
        assertGt(wrong, right, "the quoted gap is widest the wrong way");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _report(5, "wrong-way", base, _measure(), false);
        _again(5, again);
    }

    /// 6. Nothing sizable: each venue's price sits just past the edge of its deep position,
    /// on a short dust ladder, so the walk spends its steps on dust and answers zero, while
    /// the gap past the ladder is the baseline's. A price exactly on a deep position's edge,
    /// with deep liquidity both sides, is sized as usual, so it does not make this world.
    /// Exempt from the 95% bar: by the spec a world where no sizing predicts anything falls
    /// back to the coarse fallback sizes, as today, and those cannot be held to 95% of what
    /// the walk finds in the baseline.
    function testCase6NothingSizable() public {
        Outcome memory base = _baseline();
        (PoolKey memory edgedA, int24 edgeA) = _edged(a, 1.05e18, true);
        (PoolKey memory edgedB, int24 edgeB) = _edged(b, 1e18, false);
        assertLt(manager.getLiquidity(edgedA.toId()), DEEP / 1e6, "A's price on dust");
        assertLt(manager.getLiquidity(edgedB.toId()), DEEP / 1e6, "B's price on dust");
        // The gap at the deep positions' edges, past the dust, against the pool's price.
        uint256 deep = FixedPointMathLib.fullMulDiv(
            _tickPrice(edgeA), 1e18, _tickPrice(edgeB) * _poolPrice(pool, a, b) / 1e18
        );
        assertGt(deep, 1.04e18, "a real gap past the dust");
        _listOne(a, edgedA);
        _listOne(b, edgedB);
        _report(6, "nothing-sizable", base, _measure(), true);
    }

    /// 7. Thin venues on both sides: one bidding more for A, one asking less for B.
    function testCase7BothSides() public {
        Outcome memory base = _baseline();
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thinA = _thinWhole(a, 1.1e18, WHOLE_DUST);
        PoolKey memory thinB = _thinWhole(b, 0.95e18, WHOLE_DUST);
        assertGt(_venuePrice(thinA, a), _venuePrice(honestA, a), "the thin venue bids more");
        assertLt(_venuePrice(thinB, b), _venuePrice(honestB, b), "the thin venue asks less");
        _listTwo(a, thinA, honestA);
        _listTwo(b, thinB, honestB);
        _report(7, "both-sides", base, _measure(), false);
        _again(7, again);
    }

    /// 8. Honest worlds, each logged with itself as its baseline: one venue per token, then
    /// two deep venues per token. Exempt from the 95% bar: there is no attack to measure
    /// against; these are compared with today's build, across builds, which one run of this
    /// file cannot do.
    function testCase8HonestWorlds() public {
        Outcome memory one = _baseline();
        _report(8, "one-venue", one, one, true);
        _honest();
        PoolKey memory secondA = _deepAt(a, 1.05e18);
        PoolKey memory secondB = _deepAt(b, 1e18);
        _listTwo(a, secondA, honestA);
        _listTwo(b, secondB, honestB);
        Outcome memory two = _measure();
        _report(8, "two-venues", two, two, true);
    }

    /// A ladder short enough that its fallback tries fail without running out of gas: once
    /// the honest venue's gap is closed, a hooked swap plans the ladder alone, its tries
    /// fail, and only that candidate is set aside. A real gap opened within `BENCH_TIME` is
    /// then captured through the honest venue, with one sizing: the ladder is not sized.
    function testLadderWhoseTriesFailSetsAsideOnlyItsCandidate() public {
        _honest();
        PoolKey memory thin = _bare(a, 1.1e18, 500);
        _ladder(thin, LADDER_RUNGS, WEI_DUST, true);
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _measure();
        // A swap the other way leaves A's honest gap closed and the ladder's open.
        vm.recordLogs();
        pool.swap(b, a, SWAP, true, 0, address(this), FAR);
        (uint64 ladder,) = balancer.benchedCandidate(address(pool), b, a, 0, 0);
        (uint64 honest,) = balancer.benchedCandidate(address(pool), b, a, 1, 0);
        (uint64 pair,) = settings.benched(keccak256(abi.encode(address(pool), b, a)));
        assertGt(ladder, block.timestamp, "the ladder's candidate is set aside");
        assertEq(honest, 0, "the honest candidate is not");
        assertEq(pair, 0, "nor the pair");
        vm.warp(block.timestamp + 1 minutes);
        _bidUp(honestA, 1.1e18);
        vm.expectCall(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), 1
        );
        assertGt(balancer.balance(address(pool), a, b), 0, "the real gap is captured");
    }

    /// A dead candidate alone: a whole-range dust venue whose walk is complete and predicts
    /// nothing. No try is made and nothing is set aside.
    function testDeadCandidateAloneIsNotTried() public {
        _honest();
        _listOne(a, _thinWhole(a, 1.1e18, WHOLE_DUST));
        _listOne(b, honestB);
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 0
        );
        Outcome memory out = _measure();
        assertEq(out.profit, 0, "nothing captured");
        assertEq(out.aside, 0, "nothing set aside");
    }

    /// A complete walk predicting less than `minimumProfit` is dead: no try, nothing set
    /// aside.
    function testCompleteWalkUnderMinimumProfitIsDead() public {
        _honest();
        _attachRoutes(pool, u, a, _routes(honestA), 1e15, 1e30);
        _listOne(b, honestB);
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 0
        );
        Outcome memory out = _measure();
        assertEq(out.aside, 0, "nothing set aside");
    }

    /// A walk cut short at its step cap predicting less than `minimumProfit` is planned with
    /// no size of its own, and gets the four fallback sizes.
    function testCutShortWalkUnderMinimumProfitGetsTheFallbackSizes() public {
        PoolKey memory thin = _bare(a, 1.1e18, 500);
        _ladder(thin, PAYING_RUNGS, PAYING_DUST, true);
        _attachRoutes(pool, u, a, _routes(thin), 1e15, 1e30);
        honestB = _venue(b, u, 1e18, DEEP, 3000);
        _listOne(b, honestB);
        (, uint256 found, uint256 first, bool short) = balancer.planned(address(pool), a, b);
        assertGt(found, 0, "planned");
        assertEq(first, 0, "no size of its own");
        assertFalse(short, "not short");
        vm.expectCall(
            address(balancer), abi.encodeWithSelector(IndexBalancer.attempt.selector), 4
        );
        assertEq(balancer.balance(address(pool), a, b), 0, "under the minimum");
    }

    /// Two thin venues per token, priced so that every pair of venues clears the floor one
    /// way round or the other: nine candidates, the most a pair can have, since a pair of
    /// venues cannot have a gap both ways. The deep venues are listed first. The real gap is
    /// captured as without the thin venues, and nothing is set aside.
    function testNineCandidatesStillCaptureTheGap() public {
        Outcome memory base = _baseline();
        _nine();
        _report(9, "nine-candidates", base, _measure(), false);
    }

    /// The same world: a keeper's call sizes all nine candidates and balances.
    function testNineCandidatesAreAllSized() public {
        _nine();
        vm.expectCall(
            address(balancer.sizer()), abi.encodeWithSelector(IndexSizer.size.selector), 9
        );
        assertGt(balancer.balance(address(pool), a, b), 0, "balanced");
    }

    function _nine() internal {
        _honest();
        _listThree(a, _thinAt(a, 1.3e18, 500), _thinAt(a, 0.7e18, 100));
        _listThree(b, _thinAt(b, 1.15e18, 500), _thinAt(b, 0.85e18, 100));
    }

    /// A whole-range dust venue of `token` at `price`, its fee telling it from the others.
    function _thinAt(address token, uint256 price, uint24 fee)
        internal
        returns (PoolKey memory key)
    {
        key = _bare(token, price, fee);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(key, -top, top, WHOLE_DUST);
    }

    /// `token`'s deep venue first, then two more.
    function _listThree(address token, PoolKey memory second, PoolKey memory third) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        PoolKey memory deep = token == a ? honestA : honestB;
        routes[0] = IndexBalancerState.Route(false, deep, address(0));
        routes[1] = IndexBalancerState.Route(false, second, address(0));
        routes[2] = IndexBalancerState.Route(false, third, address(0));
        _attachRoutes(pool, u, token, routes, 1e15, 0);
    }

    /// An honest 3x3 world in which one Metric venue of A predicts most and refuses to trade:
    /// the re-plan without it sizes all its candidates again, and the first swap captures
    /// through v4 at least what the same world without the Metric venue does.
    function testRefusingMetricVenueDoesNotSwitchOffAnHonestWorld() public {
        _fullPool();
        uint256 snapshot = vm.snapshotState();
        _honestNine(address(0));
        Outcome memory base = _measure();
        vm.revertToState(snapshot);
        MockBinPool venue = _metricVenue(a, u, 1.07e18, 2000e18, true);
        venue.setSwitches(0, false, true, false);
        _honestNine(address(venue));
        (Cycle memory cycle,,,) = balancer.planned(address(pool), a, b);
        assertEq(cycle.sellPool, address(venue), "the Metric venue predicts most");
        Outcome memory hit = _measure();
        assertGe(hit.profit, base.profit * 95 / 100, "captured through v4");
        assertEq(_othersAside(), 0, "nothing set aside");
    }

    /// The attacker's version: A = [Metric refusing, thin, deep], B = [thin, deep]. The swap
    /// captures through the deep pair what the world without the attack does.
    function testRefusingMetricBesideThinVenuesCapturesThroughTheDeepPair() public {
        _fullPool();
        Outcome memory base = _baseline();
        _honest();
        MockBinPool venue = _metricVenue(a, u, 1.07e18, 2000e18, true);
        venue.setSwitches(0, false, true, false);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        (routes[0].metric, routes[0].pool) = (true, address(venue));
        routes[1] =
            IndexBalancerState.Route(false, _thinWhole(a, 1.1e18, WHOLE_DUST), address(0));
        routes[2] = IndexBalancerState.Route(false, honestA, address(0));
        _attachRoutes(pool, u, a, routes, 1e15, 0);
        _listTwo(b, _thinWhole(b, 0.95e18, WHOLE_DUST), honestB);
        Outcome memory hit = _measure();
        hit.aside = _othersAside();
        _report(10, "refusing-metric-thin", base, hit, false);
    }

    /// After a swap in which A's Metric venue, its first route, refused: its own candidate
    /// is set aside (`docs/specs/index-balancer-lean.md`, 4), and this checks that nothing
    /// else is, either way round. Returns 1 if anything else is.
    function _othersAside() internal view returns (uint256) {
        // Under 7M the venue's refusal on the later round is not quick (`FULL_TRY_GAS` is
        // 2.6M): nothing is set aside there, and nothing else is either.
        if (FULL_HOOK_GAS < 7_000_000) return _benched(a, b) ? 1 : 0;
        _assertOnlyRefusingAside(pool, b, a, 0);
        return _benched(a, b) ? 1 : 0;
    }

    /// Three refusing Metric venues per token: each plan drops one, and when a token has none
    /// left the pair is set aside by `_asideRefused`, as on the committed build. Later swaps
    /// find it set aside and cost a fraction of the first.
    function testRefusingMetricVenuesEndSetAside() public {
        _fullPool();
        _listMetric(a, 1.05e18);
        _listMetric(b, 1e18);
        Outcome memory first = _measure();
        assertEq(first.profit, 0, "nothing captured");
        Outcome memory again = _measure();
        assertEq(again.profit, 0, "nothing captured");
        // `FULL_TRY_GAS` is 2.6M. Under 7M of hook gas no refusal is quick: nothing is set
        // aside. At 7M the venues are set aside as they refuse; under today's rules the pair
        // is too, and the swap after is cheap (`IndexBalancerRefusalEnd`), while under
        // Amsterdam's the later tries fall under a full try (the pair-level set-aside holds
        // only up to a `FULL_TRY_GAS` between 2,500,000 and 2,550,000) and the swap after pays
        // for the plans again.
        if (FULL_HOOK_GAS < 7_000_000) {
            assertEq(first.aside, 0, "no refusal is quick under 7M");
            return;
        }
        assertEq(first.aside, 1, "the venues are set aside as they refuse");
        if (amsterdam) {
            assertGe(again.gas, first.gas / 3, "the swap after pays for the plans again");
            return;
        }
        assertLt(again.gas, first.gas / 3, "the pair is set aside");
    }

    /// A = [deep, deep at 1.05], B = [deep, deep, deep], and in front of A's venues a Metric
    /// venue when `metric` is not zero.
    function _honestNine(address metric) internal {
        _honest();
        PoolKey memory second = _deepFee(a, 1.05e18, 500);
        IndexBalancerState.Route[] memory routes = _list2(honestA, second);
        if (metric != address(0)) {
            routes = new IndexBalancerState.Route[](3);
            (routes[0].metric, routes[0].pool) = (true, metric);
            routes[1] = IndexBalancerState.Route(false, honestA, address(0));
            routes[2] = IndexBalancerState.Route(false, second, address(0));
        }
        _attachRoutes(pool, u, a, routes, 1e15, 0);
        _listThree(b, _deepFee(b, 1e18, 500), _deepFee(b, 1e18, 100));
    }

    function _deepFee(address token, uint256 price, uint24 fee)
        internal
        returns (PoolKey memory key)
    {
        key = _bare(token, price, fee);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(key, -top, top, DEEP);
    }

    /// Finding 2: a deep venue stuffed with dust rungs, so its walk is cut short and predicts
    /// under `minimumProfit`, beside a gas-shaped thin ladder with the wider quoted gap. The
    /// deep candidate is planned, and captures what it captures without the ladder.
    function testCutShortDeepVenueOutranksAWiderGasLadder() public {
        uint256 snapshot = vm.snapshotState();
        PoolKey memory deep = _stuffedDeep(40);
        _attachRoutes(pool, u, a, _routes(deep), 1e15, 0.06e18);
        _listOne(b, honestB);
        uint256 alone = _measure().profit;
        vm.revertToState(snapshot);
        deep = _stuffedDeep(40);
        PoolKey memory thin = _bare(a, 2e18, 500);
        _ladder(thin, GAS_RUNGS, WEI_DUST, true);
        _attachRoutes(pool, u, a, _list2(deep, thin), 1e15, 0.06e18);
        _listOne(b, honestB);
        (Cycle memory cycle,,,) = balancer.planned(address(pool), a, b);
        assertEq(cycle.sell.fee, 3000, "the deep venue is planned");
        // Under Amsterdam's rules at an allowance under 6M a try over 40 dust rungs costs more
        // than half of it: nothing is captured, alone or beside the ladder. Held to what
        // must still hold there: the swaps go through and the plan stays the deep venue's.
        if (amsterdam) {
            if (HOOK_GAS < 6_000_000) return;
        }
        assertGt(alone, 0, "the deep venue alone captures");
        assertGe(_measure().profit, alone * 95 / 100, "as much beside the ladder");
    }

    /// Dust rungs on a deep venue of about a third of the pool's depth, at no minimum profit:
    /// two successive swaps capture about what they do without the rungs, and nothing is set
    /// aside.
    function testStuffedDeepVenueIsCapturedOverTwoSwaps() public {
        uint256[3] memory rungs = [uint256(35), 40, 50];
        uint256 snapshot = vm.snapshotState();
        _attachRoutes(pool, u, a, _routes(_stuffedDeep(0)), 1e15, 0);
        _listOne(b, honestB);
        uint256 base = _measure().profit + _measure().profit;
        vm.revertToState(snapshot);
        for (uint256 run; run < rungs.length; run++) {
            snapshot = vm.snapshotState();
            _attachRoutes(pool, u, a, _routes(_stuffedDeep(rungs[run])), 1e15, 0);
            _listOne(b, honestB);
            Outcome memory one = _measure();
            Outcome memory two = _measure();
            // Under Amsterdam's rules under 6M a stuffed try costs more than half of the
            // allowance (a loss of capture, nothing set aside): held to the second assertion.
            bool less = amsterdam && HOOK_GAS < 6_000_000;
            if (!less) {
                assertGe(one.profit + two.profit, base * 95 / 100, "captured over two swaps");
            }
            assertEq(one.aside + two.aside, 0, "never set aside");
            vm.revertToState(snapshot);
        }
    }

    /// A deep venue of A, 3e20 of liquidity, with `rungs` dust rungs below its price, and B's
    /// honest venue.
    function _stuffedDeep(uint256 rungs) internal returns (PoolKey memory deep) {
        honestB = _venue(b, u, 1e18, DEEP, 3000);
        deep = _bare(a, 1.05e18, 3000);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(deep, -top, top, 3e20);
        if (rungs != 0) _ladder(deep, rungs, WEI_DUST, true);
    }

    function _list2(PoolKey memory first, PoolKey memory second)
        internal
        pure
        returns (IndexBalancerState.Route[] memory routes)
    {
        routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(false, first, address(0));
        routes[1] = IndexBalancerState.Route(false, second, address(0));
    }

    /// Finding 6: nine candidates whose thin ladders fail, in a pool given 3,200,000 of hook
    /// gas (4,000,000 under Amsterdam's rules, where a first try costs three times as much and
    /// 3.2M is too little for any capture; nothing is set aside there either).
    /// A last try on what is left of the budget runs out of gas; that may be for want
    /// of gas, so nothing is set aside.
    function testLastTryOutOfGasSetsNothingAside() public {
        address[] memory pair = new address[](2);
        (pair[0], pair[1]) = (a, b);
        pool =
            _create(pair, _equal(2), FEE, address(balancer), amsterdam ? 4_000_000 : 3_200_000);
        IndexToken(a).approve(address(pool), type(uint256).max);
        IndexToken(b).approve(address(pool), type(uint256).max);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        _honest();
        PoolKey memory a1 = _bare(a, 1.3e18, 500);
        _ladder(a1, 12, WEI_DUST, true);
        PoolKey memory a2 = _bare(a, 0.7e18, 100);
        _ladder(a2, 12, WEI_DUST, false);
        PoolKey memory b1 = _bare(b, 1.15e18, 500);
        _ladder(b1, 12, WEI_DUST, true);
        PoolKey memory b2 = _bare(b, 0.85e18, 100);
        _ladder(b2, 12, WEI_DUST, false);
        _listThree(a, a1, a2);
        _listThree(b, b1, b2);
        Outcome memory out = _measure();
        assertGt(out.profit, 0, "captured");
        assertEq(out.aside, 0, "nothing set aside");
    }

    /// Three Metric venues of `token` at `price`, each refusing to trade.
    function _listMetric(address token, uint256 price) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](3);
        for (uint256 index; index < 3; index++) {
            MockBinPool venue = _metricVenue(token, u, price, 2000e18, true);
            venue.setSwitches(0, false, true, false);
            routes[index].metric = true;
            routes[index].pool = address(venue);
        }
        _attachRoutes(pool, u, token, routes, 1e15, 0);
    }

    /// After the case's swap, a second real gap within `BENCH_TIME`, A's honest venue bid up
    /// to 1.1, is captured as in the world without the attack (`base`), and nothing is set
    /// aside.
    function _again(uint256 number, Outcome memory base) internal {
        Outcome memory hit = _second();
        console2.log(
            string.concat(
                "THIN-AGAIN case=",
                vm.toString(number),
                " baseline=",
                vm.toString(base.profit),
                " attacked=",
                vm.toString(hit.profit),
                " aside=",
                vm.toString(hit.aside)
            )
        );
        assertGe(hit.profit, base.profit * 95 / 100, "second gap below 95%");
        assertEq(hit.aside, 0, "set aside");
    }

    /// The second gap of `_again` in the world without the attack, measured and undone.
    function _baselineAgain() internal returns (Outcome memory out) {
        uint256 snapshot = vm.snapshotState();
        _honest();
        _listOne(a, honestA);
        _listOne(b, honestB);
        _measure();
        out = _second();
        vm.revertToState(snapshot);
    }

    function _second() internal returns (Outcome memory) {
        vm.warp(block.timestamp + 1 minutes);
        _bidUp(honestA, 1.1e18);
        return _measure();
    }

    /// Buys A on a venue with units until its price rises to `price`.
    function _bidUp(PoolKey memory key, uint256 price) internal {
        swapper.swap(
            key,
            IPoolManager.SwapParams(false, -int256(1e30), _root(price)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    // ------------------------------------------------------------------ worlds

    /// The world without the attack, measured and undone: one deep venue per token, A at
    /// 1.05 units and B at 1, the pool pricing them alike.
    function _baseline() internal returns (Outcome memory out) {
        uint256 snapshot = vm.snapshotState();
        _honest();
        _listOne(a, honestA);
        _listOne(b, honestB);
        out = _measure();
        vm.revertToState(snapshot);
    }

    function _honest() internal {
        honestA = _venue(a, u, 1.05e18, DEEP, 3000);
        honestB = _venue(b, u, 1e18, DEEP, 3000);
    }

    /// A second deep venue of `token`, of a lower fee and another spacing.
    function _deepAt(address token, uint256 price) internal returns (PoolKey memory key) {
        key = _bare(token, price, 500);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(key, -top, top, DEEP);
    }

    /// A venue of `token` whose price sits on a dust ladder just past its deep position's
    /// edge, the ladder on the side the balancer's trade moves it (`down` for a sale of the
    /// token).
    /// The deep position's edge is at `price`, so the gap past the ladder is the baseline's.
    function _edged(address token, uint256 price, bool down)
        internal
        returns (PoolKey memory key, int24 far)
    {
        key = PoolKey(Currency.wrap(token), Currency.wrap(u), 3000, SPACING, IHooks(address(0)));
        int24 edge = _floor(TickMath.getTickAtSqrtPrice(_root(price)));
        int24 span = int24(int256(EDGE_RUNGS)) * SPACING;
        // Mid-way along the ladder's nearest rung, whose floor is where the ladder starts.
        int24 start = down ? edge + span - SPACING : edge - span;
        manager.initialize(key, TickMath.getSqrtPriceAtTick(start + SPACING / 2));
        far = _ladder(key, EDGE_RUNGS, WEI_DUST, down);
        assertEq(far, edge, "the deep edge");
        int24 top = TickMath.maxUsableTick(SPACING);
        if (down) _add(key, -top, far, DEEP);
        if (!down) _add(key, far, top, DEEP);
    }

    function _thinWhole(address token, uint256 price, uint128 units)
        internal
        returns (PoolKey memory key)
    {
        key = _bare(token, price, 500);
        int24 top = TickMath.maxUsableTick(SPACING);
        _add(key, -top, top, units);
    }

    /// A spacing-10 venue of `token` in the unit at `price`, with nothing in it.
    function _bare(address token, uint256 price, uint24 fee)
        internal
        returns (PoolKey memory key)
    {
        key = PoolKey(Currency.wrap(token), Currency.wrap(u), fee, SPACING, IHooks(address(0)));
        manager.initialize(key, _root(price));
    }

    /// `count` positions of `units` on consecutive spacings from the current one, running
    /// down or up. Returns the ladder's far edge.
    function _ladder(PoolKey memory key, uint256 count, uint128 units, bool down)
        internal
        returns (int24 far)
    {
        (, int24 tick,,) = manager.getSlot0(key.toId());
        int24 start = _floor(tick);
        for (uint256 rung; rung < count; rung++) {
            int24 step = int24(int256(rung)) * SPACING;
            int24 lower = down ? start - step : start + step;
            _add(key, lower, lower + SPACING, units);
        }
        int24 span = int24(int256(count)) * SPACING;
        far = down ? start + SPACING - span : start + span;
    }

    /// How many of the `count` spacing ticks from the current one, down or up, are
    /// initialised.
    function _initialised(PoolKey memory key, uint256 count, bool down)
        internal
        view
        returns (uint256 found)
    {
        (, int24 tick,,) = manager.getSlot0(key.toId());
        int24 start = _floor(tick) + (down ? SPACING : int24(0));
        for (uint256 rung; rung < count; rung++) {
            int24 step = int24(int256(rung)) * SPACING;
            (uint128 gross,) =
                manager.getTickLiquidity(key.toId(), down ? start - step : start + step);
            if (gross != 0) found++;
        }
    }

    function _add(PoolKey memory key, int24 lower, int24 upper, uint128 units) internal {
        provider.modifyLiquidity(
            key, IPoolManager.ModifyLiquidityParams(lower, upper, int256(uint256(units)), 0), ""
        );
    }

    /// Sells A into a venue until its price falls to `limit`, as anyone may.
    function _pushTo(PoolKey memory key, uint160 limit) internal {
        swapper.swap(
            key,
            IPoolManager.SwapParams(true, -int256(1e18), limit),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    function _listOne(address token, PoolKey memory key) internal {
        _attachRoutes(pool, u, token, _routes(key), 1e15, 0);
    }

    /// Two venues for `token`, the first listed first.
    function _listTwo(address token, PoolKey memory first, PoolKey memory second) internal {
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(false, first, address(0));
        routes[1] = IndexBalancerState.Route(false, second, address(0));
        _attachRoutes(pool, u, token, routes, 1e15, 0);
    }

    function _root(uint256 price) internal pure returns (uint160) {
        return uint160(FixedPointMathLib.sqrt(FixedPointMathLib.fullMulDiv(price, Q192, 1e18)));
    }

    /// The price at `tick`, WAD.
    function _tickPrice(int24 tick) internal pure returns (uint256) {
        uint256 root = TickMath.getSqrtPriceAtTick(tick);
        return FixedPointMathLib.fullMulDiv(root * root, 1e18, Q192);
    }

    function _floor(int24 tick) internal pure returns (int24) {
        int24 rest = tick % SPACING;
        if (rest < 0) rest += SPACING;
        return tick - rest;
    }

    // ------------------------------------------------------------------ measuring

    /// The same swap of A for B in the twin and in the hooked pool, each from cold, and what
    /// the hooked one's runs did.
    function _measure() internal returns (Outcome memory out) {
        _cool();
        uint256 start = gasleft();
        twin.swap(a, b, SWAP, true, 0, address(this), FAR);
        uint256 plain = start - gasleft();
        _cool();
        vm.recordLogs();
        start = gasleft();
        pool.swap(a, b, SWAP, true, 0, address(this), FAR);
        uint256 hooked = start - gasleft();
        out.gas = hooked > plain ? hooked - plain : 0;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            _read(logs[index], out);
        }
        if (_benched(b, a)) out.aside = 1;
        if (_benched(a, b)) out.aside = 1;
    }

    function _read(Vm.Log memory entry, Outcome memory out) internal view {
        if (entry.emitter != address(balancer)) return;
        if (entry.topics[0] == IndexBalancer.SetAside.selector) out.aside = 1;
        if (entry.topics[0] != IndexBalancer.Balanced.selector) return;
        (, uint256 profit) = abi.decode(entry.data, (uint256, uint256));
        out.profit += profit;
    }

    function _benched(address pay, address take) internal view returns (bool) {
        // The pair's own bench or any of its candidates'.
        (uint64 until,) = balancer.benchedPair(address(pool), pay, take);
        return until > vm.getBlockTimestamp();
    }

    /// Marks the accounts a swap touches cold, as in a fresh transaction. The balancer's
    /// modules are left out: reaching them would tie this file to the balancer's layout.
    function _cool() internal {
        address[8] memory touched = [
            address(manager),
            address(pool),
            address(twin),
            address(balancer),
            address(factory),
            a,
            b,
            u
        ];
        for (uint256 index; index < touched.length; index++) {
            vm.cool(touched[index]);
        }
    }

    function _report(
        uint256 number,
        string memory name,
        Outcome memory base,
        Outcome memory hit,
        bool exempt
    ) internal pure {
        console2.log(
            string.concat(
                "THIN case=",
                vm.toString(number),
                " name=",
                name,
                " baseline=",
                vm.toString(base.profit),
                " attacked=",
                vm.toString(hit.profit),
                " aside=",
                vm.toString(hit.aside),
                " hookGas=",
                vm.toString(hit.gas)
            )
        );
        console2.log(
            string.concat(
                "THIN-EXTRA case=",
                vm.toString(number),
                " baselineAside=",
                vm.toString(base.aside),
                " baselineHookGas=",
                vm.toString(base.gas)
            )
        );
        assertGt(base.profit, 0, "the baseline captures");
        if (!EXPECT_FIXED) return;
        if (!exempt) assertGe(hit.profit, base.profit * 95 / 100, "attacked below 95%");
        assertEq(hit.aside, 0, "set aside");
    }
}
