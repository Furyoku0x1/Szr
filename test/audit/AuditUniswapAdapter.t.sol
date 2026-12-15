// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../../src/index/venues/UniswapVenueAdapter.sol";
import { IndexToken } from "../utils/IndexWorld.sol";
import { AuditV2Factory, AuditV2Pair } from "../utils/UniswapVenueMocks.sol";
import { IndexPoolsCustodianWorld } from "../IndexPoolsCustodianKit.t.sol";

/// @notice Adversarial review of `UniswapVenueAdapter`'s reward accounting (2026-12-14).
/// The pair is a stand-in, not real Uniswap V2 code: no V2 sources are in this repo.
contract AuditUniswapAdapterTest is IndexPoolsCustodianWorld {
    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant ACTORS = 3;
    uint256 internal constant STEPS = 24;

    uint256 internal id;
    address internal share;
    address[] internal toks;
    AuditV2Factory internal factory;
    AuditV2Pair internal pair;
    UniswapVenueAdapter internal uni;
    address internal lp = makeAddr("lp");
    address internal lp2 = makeAddr("lp2");

    // Fuzz shadow model.
    address[ACTORS] internal who;
    uint256[2][ACTORS] internal shadowScaled;
    uint256[2][ACTORS] internal paid;
    uint256[2] internal collected;
    uint256 internal checkpoints;

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (id, list) = _plainForActor();
        toks = list;
        share = _shareOf(id);
        factory = new AuditV2Factory();
        pair = new AuditV2Pair(address(factory), share, toks[0]);
        factory.set(share, toks[0], address(pair));
        uni = new UniswapVenueAdapter(IIndexPoolsVenueAccess(address(pools)));
        pools.setAdapter(address(uni), true);
        uni.setV2Factory(address(factory), true);
        pools.registerVenue(address(pair), address(uni));
        vm.roll(block.number + 1);
        _seed(id, address(pair), 2e23);
    }

    function _stake(address holder, AuditV2Pair lpToken, uint256 amount) internal {
        lpToken.mint(holder, amount);
        vm.startPrank(holder);
        lpToken.approve(address(uni), type(uint256).max);
        uni.stake(address(lpToken), amount);
        vm.stopPrank();
    }

    function _accrue(uint256 poolId, uint256 amount) internal {
        address[] memory list = pools.tokens(poolId);
        _swapSingle(poolId, list[0], list[1], amount, true);
        _swapSingle(poolId, list[1], list[0], amount, true);
    }

    // ------------------------------------------------------------------ fixed findings

    /// D4: a fee token that starts charging a transfer fee after the pool was created (the
    /// pools' pull check only stops one at entry) is credited by what arrived, so stakers
    /// are never paid out of the protocol's owed balance and `payProtocol` still succeeds.
    function testFeeOnTransferTokenIsCreditedAsReceived() public {
        IndexToken taxed = IndexToken(toks[1]);
        _accrue(id, 1e21);
        uni.harvest(address(pair));
        uint256 owedToProtocol = uni.protocolOwed(address(taxed));
        assertGt(owedToProtocol, 0);
        _stake(lp, pair, 1e18);
        _accrue(id, 1e21);
        uint256 reported = pools.earned(id, address(pair))[1];
        taxed.setFee(1000);
        uni.harvest(address(pair));
        (, uint256[] memory owed) = uni.earned(address(pair), id, lp);
        uint256 arrived = reported - reported * 1000 / 10_000;
        assertApproxEqAbs(owed[1], arrived, 1, "credited what arrived");
        uint256 held = taxed.balanceOf(address(uni));
        assertGe(held, owedToProtocol + owed[1], "adapter holds what it owes");
        vm.prank(lp);
        uni.claim(address(pair), id, toks, true);
        uni.payProtocol(address(taxed));
        assertEq(uni.protocolOwed(address(taxed)), 0);
        assertLe(taxed.balanceOf(address(uni)), 1, "only dust left");
    }

    // ------------------------------------------------------------------ attacks that fail

    /// Stake, harvest, claim and unstake in one transaction after fees accrued: the stake's
    /// own checkpoint pays the earlier fees to the earlier staker first.
    function test_attackFails_flashStakeGetsNoEarlierFees() public {
        _stake(lp, pair, 1e18);
        _accrue(id, 1e21);
        uint256[] memory pending = pools.earned(id, address(pair));
        address attacker = makeAddr("attacker");
        _stake(attacker, pair, 1e24);
        vm.startPrank(attacker);
        uni.harvest(address(pair));
        uint256[] memory got = uni.claim(address(pair), id, toks, true);
        uni.unstake(address(pair), 1e24);
        vm.stopPrank();
        assertEq(got[0] + got[1], 0, "attacker gets nothing");
        vm.prank(lp);
        got = uni.claim(address(pair), id, toks, true);
        assertApproxEqAbs(got[0], pending[0], 1);
        assertApproxEqAbs(got[1], pending[1], 1);
    }

    /// A V2 flash swap that lends the pair's shares out, harvests while they are out, and
    /// returns them (simulated with pranks in one transaction): the pair's fees were settled
    /// when the shares left, so stakers are paid in full and the borrower earns nothing.
    function test_attackFails_harvestWhileSharesFlashedOut() public {
        _stake(lp, pair, 1e18);
        _accrue(id, 1e21);
        uint256[] memory pending = pools.earned(id, address(pair));
        address borrower = makeAddr("borrower");
        uint256 lent = ERC20(share).balanceOf(address(pair)) - 1;
        vm.prank(address(pair));
        ERC20(share).transfer(borrower, lent);
        uni.harvest(address(pair));
        vm.prank(borrower);
        ERC20(share).transfer(address(pair), lent);
        uint256[] memory borrowerEarned = pools.earned(id, borrower);
        assertEq(borrowerEarned[0] + borrowerEarned[1], 0, "borrower earns nothing");
        vm.prank(lp);
        uint256[] memory got = uni.claim(address(pair), id, toks, true);
        assertApproxEqAbs(got[0], pending[0], 1);
        assertApproxEqAbs(got[1], pending[1], 1);
    }

    /// A fee token that calls back into the adapter while the adapter collects it is
    /// refused by the adapter's own guard (`payProtocol` has no other lock).
    function test_attackFails_feeTokenReentry() public {
        _stake(lp, pair, 1e18);
        _accrue(id, 1e21);
        IndexToken hook = IndexToken(toks[0]);
        hook.setReenter(address(uni), abi.encodeCall(uni.payProtocol, (toks[1])));
        vm.prank(lp);
        uni.claim(address(pair), id, toks, true);
        assertTrue(hook.reentered(), "called back");
        assertFalse(hook.reenterOk(), "re-entry refused");
        assertEq(bytes4(hook.reenterResult()), ReentrancyGuard.Reentrancy.selector);
    }

    /// An index pool whose token is a staked pair's LP token pays that LP token as a reward
    /// to another pair's stakers. Principal and rewards stay apart: both are paid in full.
    function test_attackFails_lpTokenAsFeeTokenKeepsPrincipalApart() public {
        _stake(lp, pair, 1e18);
        IndexToken other = new IndexToken(18);
        address[] memory list = _pairSorted(address(pair), address(other));
        uint256 idC = _poolWithTokens(list, _equal(2), _units(1000, 1000), FEE);
        address shareC = _shareOf(idC);
        AuditV2Pair q = new AuditV2Pair(address(factory), shareC, toks[0]);
        factory.set(shareC, toks[0], address(q));
        pools.registerVenue(address(q), address(uni));
        vm.roll(block.number + 1);
        _seed(idC, address(q), 2e23);
        _stake(lp2, q, 1e18);
        _swapSingle(idC, list[0], list[1], 1e20, true);
        _swapSingle(idC, list[1], list[0], 1e20, true);
        uni.harvest(address(q));
        (, uint256[] memory reward) = uni.earned(address(q), idC, lp2);
        uint256 lpIndex = list[0] == address(pair) ? 0 : 1;
        assertGt(reward[lpIndex], 0, "LP token paid as a reward");
        assertGe(pair.balanceOf(address(uni)), 1e18 + reward[lpIndex]);
        vm.prank(lp2);
        uni.claim(address(q), idC, list, true);
        vm.prank(lp);
        uni.unstake(address(pair), 1e18);
        assertEq(pair.balanceOf(lp), 1e18, "principal intact");
        assertEq(pair.balanceOf(lp2), reward[lpIndex], "reward paid");
        assertLe(pair.balanceOf(address(uni)), 1, "only dust left");
    }

    /// A subset claim of the LP token as a fee token, collecting it fresh, never reaches
    /// the staked principal.
    function test_attackFails_subsetClaimOfLpFeeTokenKeepsPrincipal() public {
        _stake(lp, pair, 1e18);
        IndexToken other = new IndexToken(18);
        address[] memory list = _pairSorted(address(pair), address(other));
        uint256 idC = _poolWithTokens(list, _equal(2), _units(1000, 1000), FEE);
        address shareC = _shareOf(idC);
        AuditV2Pair q = new AuditV2Pair(address(factory), shareC, toks[0]);
        factory.set(shareC, toks[0], address(q));
        pools.registerVenue(address(q), address(uni));
        vm.roll(block.number + 1);
        _seed(idC, address(q), 2e23);
        _stake(lp2, q, 1e18);
        _swapSingle(idC, list[0], list[1], 1e20, true);
        _swapSingle(idC, list[1], list[0], 1e20, true);
        uint256 lpIndex = list[0] == address(pair) ? 0 : 1;
        uint256 pending = pools.earned(idC, address(q))[lpIndex];
        assertGt(pending, 0, "LP token accrued");
        address[] memory only = new address[](1);
        only[0] = address(pair);
        vm.prank(lp2);
        uint256 got = uni.claim(address(q), idC, only, true)[0];
        assertApproxEqAbs(got, pending, 1, "the reward, not principal");
        assertGe(pair.balanceOf(address(uni)), 1e18, "principal intact");
        vm.prank(lp);
        uni.unstake(address(pair), 1e18);
        assertEq(pair.balanceOf(lp), 1e18, "principal returned");
    }

    // ------------------------------------------------------------------ fuzz

    /// Random stake, unstake, leave without harvest, claim, accrue and harvest by three
    /// stakers, against a shadow that splits every collect by the stakes at that moment.
    function testFuzz_rewardAccounting(uint256 seed) public {
        for (uint256 a; a < ACTORS; a++) {
            who[a] = makeAddr(string(abi.encode("actor", a)));
            pair.mint(who[a], 1e24);
            vm.prank(who[a]);
            pair.approve(address(uni), type(uint256).max);
        }
        for (uint256 step; step < STEPS; step++) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            _fuzzStep(seed);
        }
        for (uint256 a; a < ACTORS; a++) {
            _shadowCheckpoint();
            _claimFor(a);
        }
        _assertAccounting();
    }

    function _fuzzStep(uint256 seed) internal {
        uint256 op = seed % 9;
        uint256 a = (seed >> 8) % ACTORS;
        uint256 amount = seed >> 16;
        uint256 held = uni.staked(address(pair), who[a]);
        if (op == 0) {
            _shadowCheckpoint();
            vm.prank(who[a]);
            uni.stake(address(pair), bound(amount, 1, 1e21));
        } else if (op == 1) {
            if (held == 0) return;
            _shadowCheckpoint();
            vm.prank(who[a]);
            uni.unstake(address(pair), bound(amount, 1, held));
        } else if (op == 2) {
            if (held == 0) return;
            vm.prank(who[a]);
            uni.unstake(address(pair), bound(amount, 1, held), toks);
        } else if (op == 3) {
            _shadowCheckpoint();
            _claimFor(a);
        } else if (op == 4) {
            vm.warp(block.timestamp + 1 hours);
            _accrue(id, bound(amount, 1e15, 1e21));
        } else if (op == 5) {
            _shadowCheckpoint();
            uni.harvest(address(pair));
        } else {
            _subsetStep(op, a, amount, held);
        }
    }

    /// Steps that touch one fee token only; the other stays uncollected for later stakers.
    function _subsetStep(uint256 op, uint256 a, uint256 amount, uint256 held) internal {
        uint256 t = (amount >> 200) % 2;
        address[] memory one = new address[](1);
        one[0] = toks[t];
        if (op == 6) {
            _shadowToken(t);
            uni.harvest(address(pair), id, one);
        } else if (op == 7) {
            vm.prank(who[a]);
            paid[a][t] += uni.claim(address(pair), id, one, false)[0];
        } else {
            if (held == 0) return;
            _shadowToken(1 - t);
            vm.prank(who[a]);
            uni.unstake(address(pair), bound(amount, 1, held), one);
        }
    }

    /// What the next collect will take, split exactly by the current stakes.
    function _shadowCheckpoint() internal {
        _shadowToken(0);
        _shadowToken(1);
    }

    /// The same for one fee token, for steps that collect only that token.
    function _shadowToken(uint256 t) internal {
        uint256 pending = pools.earned(id, address(pair))[t];
        uint256 total = uni.totalStaked(address(pair));
        checkpoints++;
        collected[t] += pending;
        if (total == 0) return;
        for (uint256 a; a < ACTORS; a++) {
            uint256 stake = uni.staked(address(pair), who[a]);
            shadowScaled[a][t] += FixedPointMathLib.fullMulDiv(pending * stake, Q128, total);
        }
    }

    function _claimFor(uint256 a) internal {
        vm.prank(who[a]);
        uint256[] memory got = uni.claim(address(pair), id, toks, true);
        paid[a][0] += got[0];
        paid[a][1] += got[1];
    }

    function _assertAccounting() internal view {
        uint256 lpHeld;
        for (uint256 a; a < ACTORS; a++) {
            lpHeld += uni.staked(address(pair), who[a]);
        }
        assertEq(lpHeld, uni.totalStaked(address(pair)), "stakes add up");
        assertEq(pair.balanceOf(address(uni)), lpHeld, "LP held equals stakes");
        for (uint256 t; t < 2; t++) {
            uint256 out;
            for (uint256 a; a < ACTORS; a++) {
                uint256 fair = shadowScaled[a][t] / Q128;
                assertLe(paid[a][t], fair, "nobody gets more than their share");
                assertGe(paid[a][t] + checkpoints + 1, fair, "nobody loses more than dust");
                out += paid[a][t];
            }
            uint256 owed = uni.protocolOwed(toks[t]);
            uint256 held = ERC20(toks[t]).balanceOf(address(uni));
            assertLe(out + owed, collected[t], "paid and owed within collected");
            assertEq(held + out, collected[t], "every collected unit accounted");
            assertGe(held, owed, "protocol covered");
        }
    }
}
