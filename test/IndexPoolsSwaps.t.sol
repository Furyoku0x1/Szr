// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { KitLog, IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice Spec "Swaps" and invariant 7: split, chained and cyclic steps, net settlement and
/// the order of pulls and payments.
contract IndexPoolsSwapsTest is IndexPoolsSwapsKit {
    function _whole(address token) internal view returns (uint256) {
        return 10 ** ERC20(token).decimals();
    }

    function _hash(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    // ---------------------------------------------------------------- split

    /// Two to four pools of one pair, each different: one call with a step per pool pays and
    /// takes what a quote of each pool alone said, and the caller moves the sum.
    function testFuzzSplitEqualsTheSumOfSingles(uint256 seed, uint256 count) public {
        count = bound(count, 2, 4);
        address[] memory list = _tokens(_pair(18, 6));
        IndexPools.Step[] memory steps = new IndexPools.Step[](count);
        uint256[] memory wantIn = new uint256[](count);
        uint256[] memory wantOut = new uint256[](count);
        for (uint256 i; i < count; i++) {
            uint256 weight = bound(_hash(seed, i), 2e17, 8e17);
            uint256 units = 80_000 + 9000 * i;
            uint256 id = _poolWithTokens(
                list, _weights(weight, 1e18 - weight), _units(units, units), FEE
            );
            bool exactIn = _hash(seed, i + 10) % 2 == 0;
            uint256 amount = exactIn
                ? bound(_hash(seed, i + 20), _whole(list[0]), 3000 * _whole(list[0]))
                : bound(_hash(seed, i + 20), _whole(list[1]), 3000 * _whole(list[1]));
            steps[i] = _step(id, list[0], list[1], amount, exactIn);
            (wantIn[i], wantOut[i]) = _quote(id, list[0], list[1], amount, exactIn);
        }
        uint256 paid = _balanceOf(list[0], address(this));
        uint256 got = _balanceOf(list[1], bob);
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, bob);
        uint256 sumIn;
        uint256 sumOut;
        for (uint256 i; i < count; i++) {
            assertEq(ins[i], wantIn[i], "in");
            assertEq(outs[i], wantOut[i], "out");
            sumIn += ins[i];
            sumOut += outs[i];
        }
        assertEq(paid - _balanceOf(list[0], address(this)), sumIn, "payer moved the sum");
        assertEq(_balanceOf(list[1], bob) - got, sumOut, "recipient got the sum");
    }

    /// The same, against real single swaps on a snapshot of the same balances.
    function testSplitEqualsSequentialRealSwaps() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 first = _poolWithTokens(list, _weights(5e17, 5e17), _units(70_000, 90_000), FEE);
        uint256 second =
            _poolWithTokens(list, _weights(7e17, 3e17), _units(50_000, 40_000), FEE);
        IndexPools.Step memory a = _step(first, list[0], list[1], 4000e18, true);
        IndexPools.Step memory b = _step(second, list[0], list[1], 900e18, false);
        uint256 snap = vm.snapshotState();
        (uint256 inA, uint256 outA) = _swapSingle(first, list[0], list[1], 4000e18, true);
        (uint256 inB, uint256 outB) = _swapSingle(second, list[0], list[1], 900e18, false);
        vm.revertToState(snap);
        (uint256[] memory ins, uint256[] memory outs) = _run(_two(a, b), bob);
        assertEq(ins[0], inA);
        assertEq(outs[0], outA);
        assertEq(ins[1], inB);
        assertEq(outs[1], outB);
    }

    // ---------------------------------------------------------------- chain

    function _hops(uint8[] memory places)
        internal
        returns (address[] memory all, uint256[] memory ids)
    {
        all = _tokens(places);
        ids = new uint256[](all.length - 1);
        for (uint256 i; i + 1 < all.length; i++) {
            ids[i] = _poolWithTokens(
                _pairOf(all[i], all[i + 1]),
                _equal(2),
                _units(60_000 + 7000 * i, 70_000 + 3000 * i),
                FEE
            );
        }
    }

    /// Three hops of CHAIN steps: each hop's output is the next one's input, as if done one
    /// by one on the same pools, and neither the payer nor the recipient sees a middle token.
    function testFuzzChainEqualsHopByHop(uint256 amount) public {
        uint8[] memory places = new uint8[](4);
        places[0] = 18;
        places[1] = 6;
        places[2] = 8;
        places[3] = 12;
        (address[] memory all, uint256[] memory ids) = _hops(places);
        amount = bound(amount, _whole(all[0]) * 5, _whole(all[0]) * 4000);
        uint256 hop1 = amount;
        uint256[] memory wantOut = new uint256[](3);
        for (uint256 i; i < 3; i++) {
            (, wantOut[i]) = _quote(ids[i], all[i], all[i + 1], hop1, true);
            hop1 = wantOut[i];
        }
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = _step(ids[0], all[0], all[1], amount, true);
        steps[1] = _step(ids[1], all[1], all[2], pools.CHAIN(), true);
        steps[2] = _step(ids[2], all[2], all[3], pools.CHAIN(), true);
        uint256[4] memory held = _holdings(all, address(pools));
        uint256 paid = _balanceOf(all[0], address(this));
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, bob);
        for (uint256 i; i < 3; i++) {
            assertEq(outs[i], wantOut[i], "hop out");
        }
        assertEq(ins[1], outs[0], "chain in is the previous out");
        assertEq(ins[2], outs[1], "chain in is the previous out");
        assertEq(paid - _balanceOf(all[0], address(this)), amount, "payer pays the first in");
        assertEq(_balanceOf(all[3], bob), outs[2], "recipient gets the last out");
        _assertOnlyEnds(all, held, amount, outs[2]);
    }

    function _holdings(address[] memory all, address who)
        internal
        view
        returns (uint256[4] memory held)
    {
        for (uint256 i; i < all.length; i++) {
            held[i] = _balanceOf(all[i], who);
        }
    }

    /// The contract takes the first token in, pays the last out, and the middle ones net to
    /// nothing, so nothing of them is transferred at all.
    function _assertOnlyEnds(
        address[] memory all,
        uint256[4] memory held,
        uint256 in0,
        uint256 out3
    ) internal view {
        assertEq(_balanceOf(all[0], address(pools)), held[0] + in0);
        assertEq(_balanceOf(all[1], address(pools)), held[1]);
        assertEq(_balanceOf(all[2], address(pools)), held[2]);
        assertEq(_balanceOf(all[3], address(pools)), held[3] - out3);
        assertEq(_balanceOf(all[1], bob), 0);
        assertEq(_balanceOf(all[2], bob), 0);
    }

    /// A chain with the same pool on both hops: A to B and straight back, B to A. Priced
    /// afresh, the round trip costs the two fees, and only that net is pulled.
    function testChainBackThroughTheSamePoolPullsOnlyTheLoss() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        IndexPools.Step[] memory steps = _two(
            _step(id, list[0], list[1], 1000e18, true),
            _step(id, list[1], list[0], pools.CHAIN(), true)
        );
        uint256 heldA = _balanceOf(list[0], address(this));
        uint256 heldB = _balanceOf(list[1], address(this));
        uint256 poolB = _balanceOf(list[1], address(pools));
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, address(this));
        assertLt(outs[1], ins[0], "a round trip loses");
        assertEq(heldA - _balanceOf(list[0], address(this)), ins[0] - outs[1], "net pull");
        assertEq(_balanceOf(list[1], address(this)), heldB, "B never moved");
        assertEq(_balanceOf(list[1], address(pools)), poolB, "B never moved at the pool");
    }

    // ---------------------------------------------------------------- cycles

    function _cyclePools()
        internal
        returns (address[] memory list, uint256 first, uint256 second)
    {
        list = _tokens(_pair(18, 18));
        first = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        second = _poolWithTokens(list, _equal(2), _units(100_000, 200_000), FEE);
    }

    /// A to B on pool 1 then B to A on pool 2, with unrelated amounts: the payer moves the net
    /// of each token and nothing else, the recipient gets what the net pays out.
    function testFuzzCycleMovesOnlyTheNet(uint256 inFirst, uint256 inSecond) public {
        (address[] memory list, uint256 first, uint256 second) = _cyclePools();
        inFirst = bound(inFirst, 1e18, 8000e18);
        inSecond = bound(inSecond, 1e18, 8000e18);
        IndexPools.Step[] memory steps = _two(
            _step(first, list[0], list[1], inFirst, true),
            _step(second, list[1], list[0], inSecond, true)
        );
        int256[2] memory net;
        uint256[2] memory payer =
            [_balanceOf(list[0], address(this)), _balanceOf(list[1], address(this))];
        uint256[2] memory taker = [_balanceOf(list[0], bob), _balanceOf(list[1], bob)];
        uint256[2] memory vault =
            [_balanceOf(list[0], address(pools)), _balanceOf(list[1], address(pools))];
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, bob);
        net[0] = int256(ins[0]) - int256(outs[1]);
        net[1] = int256(ins[1]) - int256(outs[0]);
        for (uint256 k; k < 2; k++) {
            uint256 pulled = net[k] > 0 ? uint256(net[k]) : 0;
            uint256 paidOut = net[k] < 0 ? uint256(-net[k]) : 0;
            assertEq(payer[k] - _balanceOf(list[k], address(this)), pulled, "payer");
            assertEq(_balanceOf(list[k], bob) - taker[k], paidOut, "recipient");
            assertEq(_balanceOf(list[k], address(pools)) + paidOut, vault[k] + pulled, "pools");
        }
    }

    /// Pool 2 holds twice as much B per A, so A to B there and B back to A on pool 1 pays a
    /// profit in A. The trader holds nothing and has approved nothing: nothing is pulled.
    function testFuzzProfitableCyclePullsNothing(uint256 amount) public {
        (address[] memory list, uint256 first, uint256 second) = _cyclePools();
        amount = bound(amount, 1e18, 5000e18);
        address trader = makeAddr("trader");
        IndexPools.Step[] memory steps = _two(
            _step(second, list[0], list[1], amount, true),
            _step(first, list[1], list[0], pools.CHAIN(), true)
        );
        vm.prank(trader);
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, trader);
        assertEq(ins[0], amount);
        assertGt(outs[1], ins[0], "the cycle pays a profit");
        assertEq(_balanceOf(list[0], trader), outs[1] - ins[0], "only the profit");
        assertEq(_balanceOf(list[1], trader), 0);
        assertEq(ERC20(list[0]).allowance(trader, address(pools)), 0);
    }

    /// The same cycle from an account that cannot pay anything still reverts when it loses.
    function testLosingCycleNeedsThePayerToPay() public {
        (address[] memory list, uint256 first, uint256 second) = _cyclePools();
        address trader = makeAddr("trader");
        IndexPools.Step[] memory steps = _two(
            _step(first, list[0], list[1], 1000e18, true),
            _step(second, list[1], list[0], pools.CHAIN(), true)
        );
        vm.prank(trader);
        vm.expectRevert();
        pools.swap(steps, trader, FAR);
    }

    // ---------------------------------------------------------------- netting

    /// Three pools over three tokens, steps that touch every token twice: each balance moves
    /// by exactly the net, for payer, recipient and contract.
    function testNetSettlementMovesExactlyTheNet() public {
        address[] memory all = _tokens(_same(18, 3));
        uint256 ab =
            _poolWithTokens(_pairOf(all[0], all[1]), _equal(2), _units(90_000, 80_000), FEE);
        uint256 bc =
            _poolWithTokens(_pairOf(all[1], all[2]), _equal(2), _units(70_000, 95_000), FEE);
        uint256 ac =
            _poolWithTokens(_pairOf(all[0], all[2]), _equal(2), _units(60_000, 75_000), FEE);
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = _step(ab, all[0], all[1], 3000e18, true);
        steps[1] = _step(bc, all[1], all[2], 1200e18, false);
        steps[2] = _step(ac, all[2], all[0], 500e18, false);
        Snap memory snap = Snap(
            _holdings(all, address(this)), _holdings(all, bob), _holdings(all, address(pools))
        );
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, bob);
        int256[] memory net = new int256[](3);
        for (uint256 i; i < 3; i++) {
            net[_at(all, steps[i].tokenIn)] += int256(ins[i]);
            net[_at(all, steps[i].tokenOut)] -= int256(outs[i]);
        }
        _assertNets(all, net, snap);
    }

    struct Snap {
        uint256[4] payer;
        uint256[4] taker;
        uint256[4] vault;
    }

    /// Per token: the payer paid the positive net, the recipient got the negative net, and
    /// the contract's balance moved by the difference.
    function _assertNets(address[] memory all, int256[] memory net, Snap memory snap)
        internal
        view
    {
        for (uint256 k; k < net.length; k++) {
            uint256 pulled = net[k] > 0 ? uint256(net[k]) : 0;
            uint256 paidOut = net[k] < 0 ? uint256(-net[k]) : 0;
            assertEq(snap.payer[k] - _balanceOf(all[k], address(this)), pulled, "payer");
            assertEq(_balanceOf(all[k], bob) - snap.taker[k], paidOut, "recipient");
            uint256 held = _balanceOf(all[k], address(pools)) + paidOut;
            assertEq(held, snap.vault[k] + pulled, "pools");
        }
    }

    function _at(address[] memory list, address token) internal pure returns (uint256) {
        for (uint256 index; index < list.length; index++) {
            if (list[index] == token) return index;
        }
        revert("token");
    }

    /// The recipient is not the payer: the payer receives nothing of what is paid out, and a
    /// third account with an allowance cannot be charged for another's swap.
    function testRecipientDiffersFromPayer() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        uint256 payerB = _balanceOf(list[1], address(this));
        uint256 bystander = _balanceOf(list[0], alice);
        _fundAll(alice, list, 1e30);
        (, uint256 out) = _swapSingleTo(id, list[0], list[1], 100e18, bob);
        assertEq(_balanceOf(list[1], bob), out);
        assertEq(_balanceOf(list[1], address(this)), payerB, "the payer gets none");
        assertEq(_balanceOf(list[0], alice), bystander + 1e30, "a bystander is not charged");
    }

    function _swapSingleTo(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        address to
    ) internal returns (uint256 amountIn, uint256 amountOut) {
        (uint256[] memory ins, uint256[] memory outs) =
            _run(_one(_step(id, tokenIn, tokenOut, amount, true)), to);
        return (ins[0], outs[0]);
    }

    // ---------------------------------------------------------------- ordering

    /// Every pull happens before any payment: two disjoint pools pull A and C and pay B and D.
    function testAllPullsHappenBeforeAnyPayment() public {
        KitLog log = new KitLog();
        address[] memory all = _kits(_same(18, 4), log);
        for (uint256 i; i < 4; i++) {
            _mint(all[i], address(this), 1e30);
        }
        uint256 first = _kitPool(all[0], all[1], 90_000);
        uint256 second = _kitPool(all[2], all[3], 60_000);
        IndexPools.Step[] memory steps = _two(
            _step(first, all[0], all[1], 1000e18, true),
            _step(second, all[3], all[2], 1000e18, true)
        );
        uint256 before = log.count();
        _run(steps, bob);
        _assertPullsThenPayments(log, before);
    }

    function _kitPool(address one, address two, uint256 units) internal returns (uint256 id) {
        address[] memory list = _pairOf(one, two);
        if (one > two) list = _pairOf(two, one);
        id = _create(list, _equal(2), FEE, address(0), 0);
        uint256[] memory raw = _flat(2, units * 1e18);
        pools.start(id, raw, 1e24, FAR);
    }

    function _assertPullsThenPayments(KitLog log, uint256 before) internal view {
        uint256 pulls;
        uint256 pays;
        uint256 lastPull;
        uint256 firstPay = type(uint256).max;
        for (uint256 i = before; i < log.count(); i++) {
            KitLog.Entry memory entry = log.at(i);
            if (entry.to == address(pools)) {
                pulls++;
                lastPull = i;
            }
            if (entry.from == address(pools)) {
                pays++;
                if (firstPay == type(uint256).max) firstPay = i;
            }
        }
        assertEq(pulls, 2, "two tokens pulled");
        assertEq(pays, 2, "two tokens paid");
        assertLt(lastPull, firstPay, "all pulls before any payment");
    }

    /// A cycle over four tokens, so that tokens to pull and to pay interleave in the steps.
    function testPullsBeforePaymentsWhenStepsInterleave() public {
        KitLog log = new KitLog();
        address[] memory all = _kits(_same(18, 3), log);
        for (uint256 i; i < 3; i++) {
            _mint(all[i], address(this), 1e30);
        }
        uint256 ab = _kitPool(all[0], all[1], 90_000);
        uint256 bc = _kitPool(all[1], all[2], 90_000);
        uint256 ca = _kitPool(all[2], all[0], 90_000);
        IndexPools.Step[] memory steps = new IndexPools.Step[](3);
        steps[0] = _step(ab, all[0], all[1], 1000e18, true);
        steps[1] = _step(bc, all[2], all[1], 700e18, true);
        steps[2] = _step(ca, all[2], all[0], 300e18, true);
        uint256 before = log.count();
        _run(steps, bob);
        uint256 lastPull;
        uint256 firstPay = type(uint256).max;
        for (uint256 i = before; i < log.count(); i++) {
            KitLog.Entry memory entry = log.at(i);
            if (entry.to == address(pools)) lastPull = i;
            if (entry.from == address(pools)) {
                if (firstPay == type(uint256).max) firstPay = i;
            }
        }
        assertLt(lastPull, firstPay, "all pulls before any payment");
    }

    // ---------------------------------------------------------------- the same pool twice

    /// Two steps on one pool in one direction: the second is priced on what the first left.
    function testSamePoolTwicePricesAfresh() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(50_000, 50_000), FEE);
        uint256 snap = vm.snapshotState();
        (, uint256 out1) = _swapSingle(id, list[0], list[1], 5000e18, true);
        (, uint256 out2) = _swapSingle(id, list[0], list[1], 5000e18, true);
        vm.revertToState(snap);
        IndexPools.Step[] memory steps = _two(
            _step(id, list[0], list[1], 5000e18, true),
            _step(id, list[0], list[1], 5000e18, true)
        );
        (, uint256[] memory outs) = _run(steps, bob);
        assertEq(outs[0], out1);
        assertEq(outs[1], out2);
        assertLt(outs[1], outs[0], "the second price is worse");
    }

    /// The same pool in both directions in one call: priced in order, and netted.
    function testSamePoolBothDirectionsNets() public {
        address[] memory list = _tokens(_pair(18, 18));
        uint256 id = _poolWithTokens(list, _equal(2), _units(50_000, 50_000), FEE);
        uint256 snap = vm.snapshotState();
        (uint256 in1, uint256 out1) = _swapSingle(id, list[0], list[1], 5000e18, true);
        (uint256 in2, uint256 out2) = _swapSingle(id, list[1], list[0], 2000e18, true);
        vm.revertToState(snap);
        IndexPools.Step[] memory steps = _two(
            _step(id, list[0], list[1], 5000e18, true),
            _step(id, list[1], list[0], 2000e18, true)
        );
        uint256 heldB = _balanceOf(list[1], address(this));
        (uint256[] memory ins, uint256[] memory outs) = _run(steps, address(this));
        assertEq(ins[0], in1);
        assertEq(outs[0], out1);
        assertEq(ins[1], in2);
        assertEq(outs[1], out2);
        assertEq(_balanceOf(list[1], address(this)), heldB + out1 - in2, "B netted");
    }
}
