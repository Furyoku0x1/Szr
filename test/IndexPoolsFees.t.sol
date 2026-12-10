// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuardTransient } from "solady/utils/ReentrancyGuardTransient.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IIndexPools, IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Contract that holds pool shares and never calls `collect` (like a DEX pool).
contract PassiveShareHolder {
    function send(IndexShare share, address to, uint256 amount) external {
        share.transfer(to, amount);
    }
}

/// @notice Stands in for a balancer hook whose `balance()` donates profit into a pool.
contract MockBalancerDonor {
    IIndexPools internal immutable pools;

    constructor(IIndexPools pools_) {
        pools = pools_;
    }

    function donateProfit(uint256 id, address token, uint256 amount) external {
        ERC20(token).approve(address(pools), amount);
        pools.donate(id, token, amount);
    }
}

/// @notice Executes flash join -> donate/swap -> collect -> exit in one atomic call.
contract FlashFeeAttacker {
    IIndexPools internal immutable pools;

    constructor(IIndexPools pools_) {
        pools = pools_;
    }

    function attackWithBalancerDonation(
        uint256 id,
        uint256 shares,
        MockBalancerDonor balancer,
        address token,
        uint256 donation
    ) external returns (uint256[] memory collected) {
        address[] memory list = pools.tokens(id);
        pools.join(id, shares, _maxes(list.length), type(uint256).max);
        balancer.donateProfit(id, token, donation);
        collected = pools.collect(id, list);
        pools.exit(id, shares, new uint256[](list.length), new address[](0), type(uint256).max);
    }

    function attackWithOwnSwap(
        uint256 id,
        uint256 shares,
        address tokenIn,
        address tokenOut,
        uint256 swapAmount
    ) external returns (uint256 amountIn, uint256 amountOut, uint256[] memory collected) {
        address[] memory list = pools.tokens(id);
        pools.join(id, shares, _maxes(list.length), type(uint256).max);
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, tokenIn, tokenOut, swapAmount, true, 0);
        (uint256[] memory ins, uint256[] memory outs) =
            pools.swap(steps, address(this), type(uint256).max);
        amountIn = ins[0];
        amountOut = outs[0];
        collected = pools.collect(id, list);
        pools.exit(id, shares, new uint256[](list.length), new address[](0), type(uint256).max);
    }

    function _maxes(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 i; i < count; i++) {
            list[i] = type(uint256).max;
        }
    }
}

/// @notice Tests for claimable fees, fee travel on share transfers, 24-hour donation
/// releases, flash deposits, collect rules, and reentrancy protections.
///
/// Mutation coverage map (each listed mutation fails at least one test below):
/// - settle without releasing first:
///   `testLateJoinerAtNinetyPercentAndAfter`, `testExitMovesNoFeesAndFullExitCanCollect`,
///   `testDonationReleaseAndCut`
/// - skip the receiver's settlement:
///   `testCollectFirstPassesNothing`, `testTransferToExistingHolderSettlesReceiver`
/// - move fees before settling:
///   `testFullTransferMovesAllFees`, `testHalfTransferMovesHalfFees`
/// - round `moved` up:
///   `testTransferRoundsMovedDown`
/// - round `earned` up:
///   `testEarningRoundsDownAndRespectsInvariantEight`
contract IndexPoolsFeesTest is IndexPoolsWorld {
    using FixedPointMathLib for uint256;

    uint256 internal constant Q128 = 1 << 128;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal charlie = makeAddr("charlie");

    // ---------------------------------------------------------------- earning

    function testEarningProportionalToSharesAndStoredExcludesWholeFee() public {
        uint8[] memory places = new uint8[](3);
        places[0] = 18;
        places[1] = 6;
        places[2] = 8;
        uint256[] memory w = new uint256[](3);
        w[0] = 5e17;
        w[1] = 3e17;
        w[2] = 2e17;
        uint256 id = _pool(places, w, 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        uint256 totalHolders = share.balanceOf(address(this));
        share.transfer(alice, totalHolders * 3 / 10);
        share.transfer(bob, totalHolders * 2 / 10);

        uint256[] memory storedBefore = pools.balances(id);
        uint256 amountIn = 5000 * 10 ** IndexToken(list[0]).decimals();
        _swapSingle(id, list[0], list[1], amountIn, true);

        uint256 paidFee = amountIn.mulWadUp(FEE);
        uint256 cut = paidFee * pools.PROTOCOL_CUT_BPS() / 10_000;

        // stored[in] rises by amountIn less the WHOLE fee (protocol cut + holders' fee).
        assertEq(pools.balances(id)[0], storedBefore[0] + amountIn - paidFee);
        assertEq(pools.owed(list[0]), cut);

        _assertProportional(id, share, paidFee - cut);

        uint256 eAlice = pools.earned(id, alice)[0];
        uint256 aliceBalBefore = _balanceOf(list[0], alice);
        vm.prank(alice);
        uint256[] memory got = pools.collect(id, _one(list[0]));
        assertEq(got[0], eAlice);
        assertEq(_balanceOf(list[0], alice) - aliceBalBefore, eAlice);
    }

    function _assertProportional(uint256 id, IndexShare share, uint256 holderFee)
        internal
        view
    {
        uint256 supply = pools.totalSupply(id);
        uint256 eThis = pools.earned(id, address(this))[0];
        uint256 eAlice = pools.earned(id, alice)[0];
        uint256 eBob = pools.earned(id, bob)[0];
        uint256 eDead = pools.earned(id, pools.DEAD())[0];

        assertApproxEqAbs(
            eThis, share.balanceOf(address(this)).fullMulDiv(holderFee, supply), 1
        );
        assertApproxEqAbs(eAlice, share.balanceOf(alice).fullMulDiv(holderFee, supply), 1);
        assertApproxEqAbs(eBob, share.balanceOf(bob).fullMulDiv(holderFee, supply), 1);
        assertLe(eThis + eAlice + eBob + eDead, holderFee);
    }

    /// Catches mutation: round `earned` up.
    /// Tiny 1-share holders have `0 < 1 * fps < Q128`, so floor is 0 while ceil would be 1 wei
    /// each, breaking both exact floor equality and invariant 8 (sum of earned <= holderFee).
    function testEarningRoundsDownAndRespectsInvariantEight() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        // Give 10 tiny holders 1 wei of share each out of 1e24 supply.
        address[] memory tiny = new address[](10);
        for (uint256 i; i < 10; i++) {
            tiny[i] = address(uint160(0xBEEF00 + i));
            share.transfer(tiny[i], 1);
        }

        // Small swap: paidFee ~ 6000 wei, holderFee ~ 5100 wei -> 1 * fps < Q128.
        uint256 amountIn = 2e6;
        _swapSingle(id, list[0], list[1], amountIn, true);

        uint256 paidFee = amountIn.mulWadUp(FEE);
        uint256 holderFee = paidFee - (paidFee * pools.PROTOCOL_CUT_BPS() / 10_000);
        uint256 fps = pools.feesPerShare(id, list[0]);
        assertGt(fps, 0);
        assertLt(fps, Q128);

        address[] memory one = _one(list[0]);
        uint256 sumEarned =
            pools.earned(id, address(this))[0] + pools.earned(id, pools.DEAD())[0];
        for (uint256 i; i < 10; i++) {
            assertEq(pools.earned(id, tiny[i])[0], 0);
            vm.prank(tiny[i]);
            uint256[] memory paid = pools.collect(id, one);
            assertEq(paid[0], 0);
            sumEarned += paid[0];
        }

        // Verify main holder also rounds down when shares * fps is not a multiple of Q128.
        uint256 mainShares = share.balanceOf(address(this));
        assertTrue(mulmod(mainShares, fps, Q128) != 0);
        assertEq(pools.earned(id, address(this))[0], mainShares.fullMulDiv(fps, Q128));
        assertLe(sumEarned, holderFee);
    }

    // ---------------------------------------------------------------- transfers

    /// Catches mutation: move fees before settling.
    /// Sender has unsettled swap fees (stored `earned == 0`, pending `> 0`); moving before
    /// settling would move 0 and leave all fees with the sender instead of alice.
    function testFullTransferMovesAllFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        _swapSingle(id, list[1], list[0], 8_000e18, true);
        uint256[] memory expected = pools.earned(id, address(this));
        assertGt(expected[0], 0);
        assertGt(expected[1], 0);

        share.transfer(alice, share.balanceOf(address(this)));

        assertEq(pools.earned(id, address(this))[0], 0);
        assertEq(pools.earned(id, address(this))[1], 0);
        assertEq(pools.earned(id, alice)[0], expected[0]);
        assertEq(pools.earned(id, alice)[1], expected[1]);

        vm.prank(alice);
        uint256[] memory got = pools.collect(id, list);
        assertEq(got[0], expected[0]);
        assertEq(got[1], expected[1]);
    }

    /// Catches mutation: move fees before settling.
    function testHalfTransferMovesHalfFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 balBefore = share.balanceOf(address(this));
        uint256 earnedBefore = pools.earned(id, address(this))[0];
        uint256 half = balBefore / 2;

        share.transfer(alice, half);

        uint256 moved = earnedBefore.fullMulDiv(half, balBefore);
        assertEq(pools.earned(id, alice)[0], moved);
        assertEq(pools.earned(id, address(this))[0], earnedBefore - moved);
        assertEq(pools.earned(id, alice)[0] + pools.earned(id, address(this))[0], earnedBefore);
    }

    function testTransferFromMovesFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        uint256 aliceShares = share.balanceOf(address(this)) / 2;
        share.transfer(alice, aliceShares);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 aliceBefore = pools.earned(id, alice)[0];
        assertGt(aliceBefore, 0);

        uint256 sendAmount = aliceShares / 4;
        vm.prank(alice);
        share.approve(bob, sendAmount);
        vm.prank(bob);
        share.transferFrom(alice, charlie, sendAmount);

        uint256 moved = aliceBefore.fullMulDiv(sendAmount, aliceShares);
        assertEq(pools.earned(id, charlie)[0], moved);
        assertEq(pools.earned(id, alice)[0], aliceBefore - moved);
        assertEq(pools.earned(id, bob)[0], 0);
        assertEq(pools.earned(id, alice)[0] + pools.earned(id, charlie)[0], aliceBefore);
    }

    function testSelfTransferAndZeroTransferMoveNothing() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 before = pools.earned(id, address(this))[0];
        assertGt(before, 0);

        // Self-transfer moves nothing.
        share.transfer(address(this), share.balanceOf(address(this)) / 2);
        assertEq(pools.earned(id, address(this))[0], before);

        // Zero-amount transfer from a holder moves nothing.
        share.transfer(alice, 0);
        assertEq(pools.earned(id, address(this))[0], before);
        assertEq(pools.earned(id, alice)[0], 0);

        // Zero-amount transfer from a zero-balance account is harmless (no division by zero).
        vm.prank(alice);
        share.transfer(bob, 0);
        assertEq(pools.earned(id, alice)[0], 0);
        assertEq(pools.earned(id, bob)[0], 0);

        // Over-balance transfer reverts with ERC20 InsufficientBalance, not arithmetic panic.
        vm.prank(alice);
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        share.transfer(bob, 1);
    }

    /// Catches mutation: skip the receiver's settlement (0-balance receiver).
    /// After the sender collects, transferring shares to a fresh receiver whose `settledAt` is 0
    /// would hand the receiver phantom fees if the receiver were not settled first.
    function testCollectFirstPassesNothing() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        assertGt(pools.earned(id, address(this))[0], 0);
        pools.collect(id, list);
        assertEq(pools.earned(id, address(this))[0], 0);

        share.transfer(alice, share.balanceOf(address(this)));

        assertEq(pools.earned(id, alice)[0], 0);
        vm.prank(alice);
        uint256[] memory got = pools.collect(id, list);
        assertEq(got[0], 0);
    }

    /// Catches mutation: skip the receiver's settlement (existing-balance receiver).
    /// Bob already holds unsettled shares; Alice collects and transfers her shares to Bob.
    /// Skipping Bob's settlement would let Bob earn the past fee delta on Alice's shares too.
    function testTransferToExistingHolderSettlesReceiver() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        uint256 half = share.balanceOf(address(this)) / 2;
        share.transfer(bob, half);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 bobExpected = pools.earned(id, bob)[0];
        assertGt(bobExpected, 0);

        // Sender collects, then sends remaining shares to bob.
        pools.collect(id, list);
        share.transfer(bob, share.balanceOf(address(this)));

        assertEq(pools.earned(id, bob)[0], bobExpected);
        vm.prank(bob);
        uint256[] memory got = pools.collect(id, list);
        assertEq(got[0], bobExpected);
    }

    function testPassiveContractPassesFeesToRecipient() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        PassiveShareHolder passive = new PassiveShareHolder();

        uint256 sent = share.balanceOf(address(this)) / 2;
        share.transfer(address(passive), sent);

        // Both swap fees and a released donation accrue while `passive` holds the shares.
        _swapSingle(id, list[0], list[1], 10_000e18, true);
        pools.donate(id, list[1], 1_000e18);
        vm.warp(block.timestamp + pools.DONATION_RELEASE());

        uint256[] memory accrued = pools.earned(id, address(passive));
        assertGt(accrued[0], 0);
        assertGt(accrued[1], 0);

        // Passive contract never calls `collect`, yet passes all fees on when it sends shares.
        passive.send(share, alice, sent);
        assertEq(pools.earned(id, address(passive))[0], 0);
        assertEq(pools.earned(id, address(passive))[1], 0);
        assertEq(pools.earned(id, alice)[0], accrued[0]);
        assertEq(pools.earned(id, alice)[1], accrued[1]);

        uint256 alice0Before = _balanceOf(list[0], alice);
        uint256 alice1Before = _balanceOf(list[1], alice);
        vm.prank(alice);
        pools.collect(id, list);
        assertEq(_balanceOf(list[0], alice) - alice0Before, accrued[0]);
        assertEq(_balanceOf(list[1], alice) - alice1Before, accrued[1]);
    }

    /// Catches mutation: round `moved` up.
    /// Uses a transfer whose `earned * amount` is not divisible by `fromBalance` so rounding
    /// `moved` up differs by 1 wei from floor.
    function testTransferRoundsMovedDown() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 fromBalance = share.balanceOf(address(this));
        uint256 fromEarned = pools.earned(id, address(this))[0];

        // Pick a transfer amount with non-zero remainder in `fromEarned * amount % fromBalance`.
        uint256 amount = 1;
        assertTrue(mulmod(fromEarned, amount, fromBalance) != 0);

        share.transfer(alice, amount);

        uint256 expectedMoved = fromEarned.fullMulDiv(amount, fromBalance);
        assertEq(pools.earned(id, alice)[0], expectedMoved);
        assertEq(pools.earned(id, address(this))[0], fromEarned - expectedMoved);
        assertEq(pools.earned(id, alice)[0] + pools.earned(id, address(this))[0], fromEarned);
    }

    function testFuzzTransferPreservesEarnedSum(
        uint256 aliceRaw,
        uint256 bobRaw,
        uint256 sendRaw,
        uint256 swapRaw
    ) public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        uint256 available = share.balanceOf(address(this));
        uint256 aliceShares = bound(aliceRaw, 1, available / 2);
        uint256 bobShares = bound(bobRaw, 0, available / 4);
        share.transfer(alice, aliceShares);
        if (bobShares != 0) share.transfer(bob, bobShares);

        // Two swaps with a partial collect in between so both stored and pending fees exist.
        uint256 swapAmt = bound(swapRaw, 1e12, 10_000e18);
        _swapSingle(id, list[0], list[1], swapAmt, true);
        if (bobShares != 0) {
            vm.prank(bob);
            pools.collect(id, _one(list[0]));
        }
        _swapSingle(id, list[0], list[1], swapAmt, true);

        uint256 sendAmount = bound(sendRaw, 0, aliceShares);
        _assertTransferSum(id, share, aliceShares, sendAmount);
    }

    function _assertTransferSum(
        uint256 id,
        IndexShare share,
        uint256 aliceShares,
        uint256 sendAmount
    ) internal {
        uint256 aliceBefore = pools.earned(id, alice)[0];
        uint256 bobBefore = pools.earned(id, bob)[0];
        uint256 bystanderBefore = pools.earned(id, address(this))[0];

        vm.prank(alice);
        share.transfer(bob, sendAmount);

        uint256 aliceAfter = pools.earned(id, alice)[0];
        uint256 bobAfter = pools.earned(id, bob)[0];
        assertEq(aliceAfter + bobAfter, aliceBefore + bobBefore);
        uint256 moved = sendAmount == 0 ? 0 : aliceBefore.fullMulDiv(sendAmount, aliceShares);
        assertEq(bobAfter, bobBefore + moved);
        assertEq(aliceAfter, aliceBefore - moved);
        assertEq(pools.earned(id, address(this))[0], bystanderBefore);
    }

    // ---------------------------------------------------------------- join & exit

    function testJoinMovesNoFees() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        uint256 aliceInit = share.balanceOf(address(this)) / 4;
        share.transfer(alice, aliceInit);
        _fundAll(alice, list, 1e30);

        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 aliceBefore = pools.earned(id, alice)[0];
        uint256 creatorBefore = pools.earned(id, address(this))[0];

        // Alice doubles her shares via join: neither holder's earned changes.
        vm.prank(alice);
        pools.join(id, aliceInit, _maxes(2), FAR);
        assertEq(pools.earned(id, alice)[0], aliceBefore);
        assertEq(pools.earned(id, address(this))[0], creatorBefore);

        // Next swap accrues in proportion to alice's new share count.
        _swapSingle(id, list[0], list[1], 10_000e18, true);
        uint256 aliceDelta = pools.earned(id, alice)[0] - aliceBefore;
        uint256 creatorDelta = pools.earned(id, address(this))[0] - creatorBefore;
        uint256 expectedRatio =
            aliceDelta.fullMulDiv(share.balanceOf(address(this)), share.balanceOf(alice));
        assertApproxEqAbs(expectedRatio, creatorDelta, 2);
    }

    /// Catches mutation: settle without releasing first.
    /// Half of a donation has elapsed before Alice exits all her shares; without releasing first,
    /// Alice would settle at zero and lose her first-half share permanently on burn.
    function testExitMovesNoFeesAndFullExitCanCollect() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        uint256 period = pools.DONATION_RELEASE();
        uint256 half = period / 2;

        uint256 aliceShares = share.balanceOf(address(this)) / 2;
        share.transfer(alice, aliceShares);

        _swapSingle(id, list[0], list[1], 5_000e18, true);
        pools.donate(id, list[1], 2_000e18);
        vm.warp(block.timestamp + half);

        uint256[] memory aliceBefore = pools.earned(id, alice);
        uint256[] memory creatorBefore = pools.earned(id, address(this));
        assertGt(aliceBefore[0], 0);
        assertGt(aliceBefore[1], 0);

        // Full exit: alice burns 100% of her shares and keeps every wei earned up to exit.
        vm.prank(alice);
        pools.exit(id, aliceShares, _zeros(2), _none(), FAR);
        assertEq(share.balanceOf(alice), 0);
        assertEq(pools.earned(id, alice)[0], aliceBefore[0]);
        assertEq(pools.earned(id, alice)[1], aliceBefore[1]);
        assertEq(pools.earned(id, address(this))[0], creatorBefore[0]);
        assertEq(pools.earned(id, address(this))[1], creatorBefore[1]);

        // Remaining donation releases only to remaining holders; alice earns nothing more.
        vm.warp(block.timestamp + period - half);
        assertEq(pools.earned(id, alice)[1], aliceBefore[1]);
        assertGt(pools.earned(id, address(this))[1], creatorBefore[1]);

        // Alice can still collect both tokens with zero shares.
        uint256 a0 = _balanceOf(list[0], alice);
        uint256 a1 = _balanceOf(list[1], alice);
        vm.prank(alice);
        uint256[] memory got = pools.collect(id, list);
        assertEq(got[0], aliceBefore[0]);
        assertEq(got[1], aliceBefore[1]);
        assertEq(_balanceOf(list[0], alice) - a0, aliceBefore[0]);
        assertEq(_balanceOf(list[1], alice) - a1, aliceBefore[1]);
    }

    // ---------------------------------------------------------------- donations

    /// Catches mutation: settle without releasing first (in `collect`).
    function testDonationReleaseAndCut() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256 storedBefore = pools.balances(id)[0];
        uint256 period = pools.DONATION_RELEASE();
        assertEq(period, 24 hours);

        uint256 donation = 10_000e18;
        uint256 cut = donation * pools.DONATION_CUT_BPS() / 10_000;
        uint256 net = donation - cut;
        assertEq(cut, 3_000e18);

        pools.donate(id, list[0], donation);
        assertEq(pools.owed(list[0]), cut);
        assertEq(pools.balances(id)[0], storedBefore);
        assertEq(pools.unreleased(id, list[0]), net);
        assertEq(pools.earned(id, address(this))[0], 0);

        // Halfway through the period: half released; `collect` releases before settling.
        vm.warp(block.timestamp + period / 2);
        uint256 expectedHalf =
            _share(id).balanceOf(address(this)).fullMulDiv(net / 2, pools.totalSupply(id));
        uint256[] memory paid = pools.collect(id, _one(list[0]));
        assertApproxEqAbs(paid[0], expectedHalf, 1);
        assertEq(pools.balances(id)[0], storedBefore);

        // End of the period: rest released; stored balance still untouched.
        vm.warp(block.timestamp + period - period / 2);
        assertEq(pools.unreleased(id, list[0]), 0);
        uint256[] memory paidRest = pools.collect(id, _one(list[0]));
        assertApproxEqAbs(paidRest[0], expectedHalf, 1);
        assertEq(pools.balances(id)[0], storedBefore);
    }

    /// Catches mutation: settle without releasing first (in `join`).
    /// If `join` settled Alice before releasing the first 90% of the period, Alice would claim a
    /// 50% share of the full release instead of only the final tenth.
    function testLateJoinerAtNinetyPercentAndAfter() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        _fundAll(alice, list, 1e30);
        _fundAll(bob, list, 1e30);

        uint256 period = pools.DONATION_RELEASE();
        uint256 tenth = period / 10;
        uint256 donation = 10_000e18;
        uint256 net = donation - donation * pools.DONATION_CUT_BPS() / 10_000; // 7_000e18
        pools.donate(id, list[0], donation);

        // At 90% of the period: Alice joins with 1e24 shares (50% of new supply 2e24).
        vm.warp(block.timestamp + period - tenth);
        uint256 existingSupply = pools.totalSupply(id);
        vm.prank(alice);
        pools.join(id, existingSupply, _maxes(2), FAR);
        assertEq(pools.earned(id, alice)[0], 0);

        // End of period: only the last tenth (700e18) released across 2e24 -> Alice gets 350e18.
        vm.warp(block.timestamp + tenth);
        uint256 lastTenth = net / 10;
        assertApproxEqAbs(pools.earned(id, alice)[0], lastTenth / 2, 2);

        // After the period: Bob joins after release finished and gets nothing.
        vm.warp(block.timestamp + tenth);
        vm.prank(bob);
        pools.join(id, existingSupply, _maxes(2), FAR);
        vm.warp(block.timestamp + period);
        assertEq(pools.earned(id, bob)[0], 0);
    }

    function testDonationWeightedEndTimeRule() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256 period = pools.DONATION_RELEASE();

        // First donation at t0: net 7_000e18 over `period`.
        pools.donate(id, list[0], 10_000e18);
        vm.warp(block.timestamp + period / 2);
        // Half elapsed: held = 3_500e18, left = period / 2.
        assertEq(pools.unreleased(id, list[0]), 3_500e18);

        // Second donation: net 14_000e18 -> weighted left = (3500*(P/2) + 14000*P)/17500 = 0.9*P.
        pools.donate(id, list[0], 20_000e18);
        assertEq(pools.unreleased(id, list[0]), 17_500e18);
        uint256 weighted = (3_500 * (period / 2) + 14_000 * period) / 17_500;

        // Halfway through weighted time: exactly half (8_750e18) remains unreleased.
        vm.warp(block.timestamp + weighted / 2);
        assertEq(pools.unreleased(id, list[0]), 8_750e18);

        // 1 second before weighted end: still non-zero; at weighted end: zero.
        vm.warp(block.timestamp + weighted - weighted / 2 - 1);
        assertGt(pools.unreleased(id, list[0]), 0);
        vm.warp(block.timestamp + 1);
        assertEq(pools.unreleased(id, list[0]), 0);

        // Non-divisible weighted end-time rounds down:
        // held = 700e18 with left = period / 3, added = 4_200e18 -> denominator 7 doesn't divide.
        pools.donate(id, list[0], 3_000e18); // net 2_100e18 over `period`
        uint256 twoThirds = 2 * period / 3;
        vm.warp(block.timestamp + twoThirds); // held = 700e18, left = period / 3
        pools.donate(id, list[0], 6_000e18); // added = 4_200e18
        uint256 left = period - twoThirds;
        uint256 numer = 700 * left + 4_200 * period;
        assertTrue(numer % 4_900 != 0, "weighted end-time must be non-divisible");
        uint256 floored = numer / 4_900;
        vm.warp(block.timestamp + floored - 1);
        assertGt(pools.unreleased(id, list[0]), 0);
        vm.warp(block.timestamp + 1);
        assertEq(pools.unreleased(id, list[0]), 0);
    }

    // ---------------------------------------------------------------- flash deposit

    function testFlashDepositWithDonationGainsNothing() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);

        MockBalancerDonor balancer = new MockBalancerDonor(pools);
        IndexToken(list[0]).mint(address(balancer), 10_000e18);

        FlashFeeAttacker attacker = new FlashFeeAttacker(pools);
        _fundAll(address(attacker), list, 1e30);
        uint256 bal0Before = _balanceOf(list[0], address(attacker));
        uint256 bal1Before = _balanceOf(list[1], address(attacker));

        // Join 100x existing supply, balancer donates, attacker collects and exits in one call.
        uint256[] memory collected =
            attacker.attackWithBalancerDonation(id, 100e24, balancer, list[0], 10_000e18);

        assertEq(collected[0], 0);
        assertEq(collected[1], 0);
        assertLe(_balanceOf(list[0], address(attacker)), bal0Before);
        assertLe(_balanceOf(list[1], address(attacker)), bal1Before);
    }

    function testFlashDepositWithOwnSwapGetsNoMoreThanOwnFee() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);

        FlashFeeAttacker attacker = new FlashFeeAttacker(pools);
        _fundAll(address(attacker), list, 1e30);

        uint256 swapAmount = 10_000e18;
        uint256 paidFee = swapAmount.mulWadUp(FEE);
        uint256 cut = paidFee * pools.PROTOCOL_CUT_BPS() / 10_000;

        (uint256 amountIn,, uint256[] memory collected) =
            attacker.attackWithOwnSwap(id, 100e24, list[0], list[1], swapAmount);

        assertEq(amountIn, swapAmount);
        // Attacker never recovers more than its own swap fee (and loses at least the 15% cut).
        assertGt(collected[0], 0);
        assertLt(collected[0], paidFee);
        assertLe(collected[0], paidFee - cut);
        assertEq(collected[1], 0);
    }

    // ---------------------------------------------------------------- collect

    function testCollectRules() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);

        share.transfer(alice, share.balanceOf(address(this)) / 2);

        // Zero earned is harmless.
        vm.prank(alice);
        uint256[] memory zeroPaid = pools.collect(id, list);
        assertEq(zeroPaid[0], 0);
        assertEq(zeroPaid[1], 0);

        _swapSingle(id, list[0], list[1], 5_000e18, true);
        _swapSingle(id, list[1], list[0], 5_000e18, true);
        uint256[] memory owed = pools.earned(id, alice);
        assertGt(owed[0], 0);
        assertGt(owed[1], 0);

        // Paused token left off the list does not block collecting the other token.
        // Listing token 0 twice pays once and pays msg.sender (alice) only.
        IndexToken(list[1]).setPaused(true);
        address[] memory dup = new address[](2);
        dup[0] = list[0];
        dup[1] = list[0];
        uint256 aliceBefore = _balanceOf(list[0], alice);
        vm.prank(alice);
        vm.expectEmit(true, true, true, true);
        emit IndexPoolsState.Collected(id, alice, list[0], owed[0]);
        uint256[] memory got = pools.collect(id, dup);
        assertEq(got[0], owed[0]);
        assertEq(got[1], 0);
        assertEq(_balanceOf(list[0], alice) - aliceBefore, owed[0]);

        // Including the paused token reverts; unpausing allows collecting it.
        vm.prank(alice);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        pools.collect(id, _one(list[1]));

        IndexToken(list[1]).setPaused(false);
        vm.prank(alice);
        uint256[] memory got1 = pools.collect(id, _one(list[1]));
        assertEq(got1[0], owed[1]);

        // Unknown token reverts.
        vm.prank(alice);
        vm.expectRevert(IndexPoolsState.UnknownToken.selector);
        pools.collect(id, _one(makeAddr("unknown")));
    }

    // ---------------------------------------------------------------- re-entry

    function testReentrantTokenFromCollectBlocked() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        IndexToken token = IndexToken(list[0]);

        // Give the token contract shares and tokens so each attempted re-entry would otherwise
        // be valid if the reentrancy lock were absent.
        share.transfer(address(token), share.balanceOf(address(this)) / 4);
        _fundAll(address(token), list, 1e30);
        _swapSingle(id, list[0], list[1], 5_000e18, true);

        uint256 expected = pools.earned(id, address(this))[0];
        assertGt(expected, 0);

        // 1. Callback into collect.
        uint256 snap = vm.snapshotState();
        token.setReenter(
            address(pools), abi.encodeCall(IndexPoolsAux.collect, (id, _one(list[0])))
        );
        uint256 balBefore = _balanceOf(list[0], address(this));
        uint256[] memory got = pools.collect(id, _one(list[0]));
        assertEq(got[0], expected);
        assertEq(_balanceOf(list[0], address(this)) - balBefore, expected);
        _assertReenterBlocked(token);

        // 2. Callback into share transfer.
        vm.revertToState(snap);
        token.setReenter(address(share), abi.encodeCall(ERC20.transfer, (alice, 1e18)));
        pools.collect(id, _one(list[0]));
        _assertReenterBlocked(token);

        // 3. Callback into join.
        vm.revertToState(snap);
        token.setReenter(
            address(pools), abi.encodeCall(IndexPoolsAux.join, (id, 1e18, _maxes(2), FAR))
        );
        pools.collect(id, _one(list[0]));
        _assertReenterBlocked(token);

        // 4. Callback into swap.
        vm.revertToState(snap);
        token.setReenter(
            address(pools),
            abi.encodeCall(
                IndexPools.swap,
                (_singleStep(id, list[0], list[1], 1e18, true), address(token), FAR)
            )
        );
        pools.collect(id, _one(list[0]));
        _assertReenterBlocked(token);
    }

    function testShareTransferDuringPoolOperationsReverts() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        IndexShare share = _share(id);
        IndexToken token = IndexToken(list[0]);

        share.transfer(address(token), 1e20);
        bytes memory moveShares = abi.encodeCall(ERC20.transfer, (alice, 1e18));
        uint256 snap = vm.snapshotState();

        // During join.
        token.setReenter(address(share), moveShares);
        pools.join(id, 1e20, _maxes(2), FAR);
        _assertReenterBlocked(token);

        // During exit.
        vm.revertToState(snap);
        token.setReenter(address(share), moveShares);
        pools.exit(id, 1e20, _zeros(2), _none(), FAR);
        _assertReenterBlocked(token);

        // During swap.
        vm.revertToState(snap);
        token.setReenter(address(share), moveShares);
        _swapSingle(id, list[0], list[1], 1_000e18, true);
        _assertReenterBlocked(token);

        // During donate.
        vm.revertToState(snap);
        token.setReenter(address(share), moveShares);
        pools.donate(id, list[0], 1_000e18);
        _assertReenterBlocked(token);

        // Direct call to shareMoved from non-share reverts NotShare.
        vm.expectRevert(IndexPoolsState.NotShare.selector);
        pools.shareMoved(address(this), 1, alice, 0, 1);
    }

    // ---------------------------------------------------------------- helpers

    function _one(address token) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = token;
    }

    function _assertReenterBlocked(IndexToken token) internal view {
        assertTrue(token.reentered());
        assertFalse(token.reenterOk());
        assertEq(bytes4(token.reenterResult()), ReentrancyGuardTransient.Reentrancy.selector);
    }
}
