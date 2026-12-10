// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsHandlerBase, Snap } from "./IndexPoolsHandlerBase.sol";

/// What a swap's checks need to remember from before it ran.
struct Run {
    address actor;
    address recipient;
    uint256 mask;
    uint256[] ins;
    uint256[] outs;
    uint256[5] contractBefore;
    uint256[5] actorBefore;
    uint256[5] recipientBefore;
    uint256[5] owedBefore;
    uint256[4][5] storedBefore;
}

/// @dev Swap actions: single, split over same-pair pools, chained and cyclic. Each books the
/// ghosts and checks the fee, the books, the owed figures and net settlement against figures
/// worked out here, not read back from the contract.
abstract contract IndexPoolsSwapHandler is IndexPoolsHandlerBase {
    using FixedPointMathLib for uint256;

    function swapSingle(uint256 seed, uint256 amount, bool exactIn) external {
        uint256 id = _id(seed);
        uint256 count = poolTokens[id].length;
        uint256 posIn = (seed >> 8) % count;
        uint256 posOut = (posIn + 1 + (seed >> 16) % (count - 1)) % count;
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = _step(id, posIn, posOut, amount, exactIn);
        _runSwap(steps, _actor(seed >> 24), seed >> 40, A_SWAP);
    }

    /// Two same-pair pools at once: pools 1 and 2 on tokens 0 and 1, or 3 and 4 on 2 and 3.
    function swapSplit(uint256 seed, uint256 first, uint256 second, uint256 kinds) external {
        bool low = seed & 1 == 0;
        address tokenIn = toks[low ? 0 : 2];
        address tokenOut = toks[low ? 1 : 3];
        if (seed & 2 != 0) (tokenIn, tokenOut) = (tokenOut, tokenIn);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _stepFor(low ? 1 : 3, tokenIn, tokenOut, first, kinds & 1 == 0);
        steps[1] = _stepFor(low ? 2 : 4, tokenIn, tokenOut, second, kinds & 2 == 0);
        _runSwap(steps, _actor(seed >> 8), seed >> 24, A_SPLIT);
    }

    /// A chain of 2 to 4 steps, each paying with the last step's output.
    function swapChain(uint256 seed, uint256 amount, uint256 length) external {
        length = 2 + length % 3;
        IndexPools.Step[] memory steps = _walk(seed, amount, length, false);
        _runSwap(steps, _actor(seed >> 100), seed >> 120, A_CHAIN);
    }

    /// A chain whose last step ends in the token it began with.
    function swapCycle(uint256 seed, uint256 amount, uint256 length) external {
        length = 2 + length % 3;
        IndexPools.Step[] memory steps = _walk(seed, amount, length, true);
        _runSwap(steps, _actor(seed >> 100), seed >> 120, A_CYCLE);
    }

    // ---------------------------------------------------------------- building steps

    function _step(uint256 id, uint256 posIn, uint256 posOut, uint256 amount, bool exactIn)
        internal
        view
        returns (IndexPools.Step memory step)
    {
        uint256[] memory bal = pools.balances(id);
        step.id = id;
        step.tokenIn = poolTokens[id][posIn];
        step.tokenOut = poolTokens[id][posOut];
        step.exactIn = exactIn;
        step.amount = _size(bal[exactIn ? posIn : posOut], amount, 2500);
        step.limit = exactIn ? 0 : FAR;
    }

    function _stepFor(
        uint256 id,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) internal view returns (IndexPools.Step memory) {
        return _step(id, _pos(id, tokenIn), _pos(id, tokenOut), amount, exactIn);
    }

    function _walk(uint256 seed, uint256 amount, uint256 length, bool cyclic)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](length);
        uint256 id = _id(seed);
        uint256 posIn = (seed >> 8) % poolTokens[id].length;
        address start = poolTokens[id][posIn];
        address current = start;
        for (uint256 i; i < length; i++) {
            uint256 pick = seed >> (16 + 12 * i);
            bool last = i == length - 1;
            if (i != 0) id = _poolFor(current, start, cyclic && last, pick);
            posIn = _pos(id, current);
            uint256 posOut = _outPos(id, posIn, start, cyclic && last, pick >> 4);
            if (i == 0) {
                steps[i] = _step(id, posIn, posOut, amount, true);
            } else {
                steps[i] = IndexPools.Step(
                    id, current, poolTokens[id][posOut], pools.CHAIN(), true, 0
                );
            }
            current = poolTokens[id][posOut];
        }
    }

    /// A pool holding `current`; when `wantStart`, one that also holds `start` if any does.
    function _poolFor(address current, address start, bool wantStart, uint256 pick)
        internal
        view
        returns (uint256)
    {
        uint256[] storage list = poolsOf[current];
        if (wantStart) {
            for (uint256 n; n < list.length; n++) {
                uint256 candidate = list[(pick + n) % list.length];
                if (current == start) break;
                if (_pos(candidate, start) != type(uint256).max) return candidate;
            }
        }
        return list[pick % list.length];
    }

    function _outPos(uint256 id, uint256 posIn, address start, bool wantStart, uint256 pick)
        internal
        view
        returns (uint256)
    {
        if (wantStart) {
            uint256 home = _pos(id, start);
            if (home != type(uint256).max) {
                if (home != posIn) return home;
            }
        }
        uint256 count = poolTokens[id].length;
        return (posIn + 1 + pick % (count - 1)) % count;
    }

    // ---------------------------------------------------------------- running a swap

    function _runSwap(
        IndexPools.Step[] memory steps,
        address actor,
        uint256 who,
        uint256 action
    ) internal {
        Run memory r;
        r.actor = actor;
        r.recipient = who & 1 == 0 ? actor : _actor(who >> 1);
        r.mask = _maskOf(steps);
        _capture(r);
        Snap memory before = _snap();
        address recipient = r.recipient;
        vm.prank(actor);
        try pools.swap(steps, recipient, FAR) returns (
            uint256[] memory ins, uint256[] memory outs
        ) {
            r.ins = ins;
            r.outs = outs;
            _verifyRun(steps, r, before);
            _countClosed(steps, action);
            _ok(action);
        } catch (bytes memory err) {
            _refused(action, err, true);
        }
    }

    /// A cycle that did not close (it met its start token early, or no pool let it return)
    /// is only a chain; this counts the ones that really end where they began.
    function _countClosed(IndexPools.Step[] memory steps, uint256 action) internal {
        if (action != A_CYCLE) return;
        if (steps[steps.length - 1].tokenOut == steps[0].tokenIn) closedCycles++;
    }

    function _maskOf(IndexPools.Step[] memory steps) internal pure returns (uint256 mask) {
        for (uint256 i; i < steps.length; i++) {
            mask |= 1 << steps[i].id;
        }
    }

    function _capture(Run memory r) internal view {
        for (uint256 t; t < toks.length; t++) {
            r.contractBefore[t] = _balanceOf(toks[t], address(pools));
            r.actorBefore[t] = _balanceOf(toks[t], r.actor);
            r.recipientBefore[t] = _balanceOf(toks[t], r.recipient);
            r.owedBefore[t] = pools.owed(toks[t]);
        }
        for (uint256 id = 1; id <= POOLS; id++) {
            if (r.mask & (1 << id) == 0) continue;
            uint256[] memory bal = pools.balances(id);
            for (uint256 k; k < bal.length; k++) {
                r.storedBefore[id][k] = bal[k];
            }
        }
    }

    function _verifyRun(IndexPools.Step[] memory steps, Run memory r, Snap memory before)
        internal
    {
        int256[4][5] memory expected;
        int256[5] memory expectedOwed;
        _bookSteps(steps, r, expected, expectedOwed);
        _checkBooks(r, expected);
        _checkOwed(r, expectedOwed);
        _checkNet(steps, r);
        Snap memory later = _verify(before, r.mask, K_RISE, address(0), address(0));
        _checkValue(before, later, r.mask);
    }

    /// Works each step's fee and cut out from the amounts the swap returned, books the
    /// credited fees into the ghosts and the expected change of every stored balance.
    function _bookSteps(
        IndexPools.Step[] memory steps,
        Run memory r,
        int256[4][5] memory expected,
        int256[5] memory expectedOwed
    ) internal {
        for (uint256 i; i < steps.length; i++) {
            IndexPools.Step memory step = steps[i];
            uint256 id = step.id;
            uint256 posIn = _pos(id, step.tokenIn);
            uint256 fee = _paidFee(steps, r, i);
            uint256 cut = fee * 1500 / 10_000;
            swapCredit[id][step.tokenIn] += fee - cut;
            expectedOwed[_tokIndex(step.tokenIn)] += int256(cut);
            owedGhost[step.tokenIn] += cut;
            expected[id][posIn] += int256(r.ins[i] - fee);
            expected[id][_pos(id, step.tokenOut)] -= int256(r.outs[i]);
        }
    }

    /// An exact-in step's fee is `amountIn * fee` rounded up. An exact-out step's is read
    /// from the change of the pool's stored balance (its pool is in the swap once) and must
    /// lie within two wei of `amountIn * fee`.
    function _paidFee(IndexPools.Step[] memory steps, Run memory r, uint256 i)
        internal
        returns (uint256 fee)
    {
        IndexPools.Step memory step = steps[i];
        uint256 rate = poolFee[step.id];
        if (step.exactIn) return r.ins[i].mulWadUp(rate);
        uint256 posIn = _pos(step.id, step.tokenIn);
        uint256 after_ = pools.balances(step.id)[posIn];
        fee = r.ins[i] - (after_ - r.storedBefore[step.id][posIn]);
        uint256 near = r.ins[i].mulWad(rate);
        if (fee + 2 < near) feeOff = true;
        if (fee > near + 2) feeOff = true;
    }

    function _checkBooks(Run memory r, int256[4][5] memory expected) internal {
        for (uint256 id = 1; id <= POOLS; id++) {
            if (r.mask & (1 << id) == 0) continue;
            uint256[] memory bal = pools.balances(id);
            for (uint256 k; k < bal.length; k++) {
                int256 want = int256(r.storedBefore[id][k]) + expected[id][k];
                if (int256(bal[k]) != want) bookMismatch = true;
            }
        }
    }

    function _checkOwed(Run memory r, int256[5] memory expectedOwed) internal {
        for (uint256 t; t < toks.length; t++) {
            int256 want = int256(r.owedBefore[t]) + expectedOwed[t];
            if (int256(pools.owed(toks[t])) != want) owedWrong = true;
        }
    }

    /// Invariant 7: the contract's balance of each token moves by the net of the steps, the
    /// caller pays only a net amount owed, and the recipient gets only a net amount due.
    function _checkNet(IndexPools.Step[] memory steps, Run memory r) internal {
        for (uint256 t; t < toks.length; t++) {
            int256 net;
            for (uint256 i; i < steps.length; i++) {
                if (steps[i].tokenIn == toks[t]) net += int256(r.ins[i]);
                if (steps[i].tokenOut == toks[t]) net -= int256(r.outs[i]);
            }
            uint256 balance = _balanceOf(toks[t], address(pools));
            if (int256(balance) != int256(r.contractBefore[t]) + net) netMismatch = true;
            _checkParties(r, t, net);
        }
    }

    function _checkParties(Run memory r, uint256 t, int256 net) internal {
        int256 actorMove = int256(_balanceOf(toks[t], r.actor)) - int256(r.actorBefore[t]);
        if (r.actor == r.recipient) {
            if (actorMove != -net) netMismatch = true;
            return;
        }
        int256 recipientMove =
            int256(_balanceOf(toks[t], r.recipient)) - int256(r.recipientBefore[t]);
        if (actorMove != (net > 0 ? -net : int256(0))) netMismatch = true;
        if (recipientMove != (net < 0 ? -net : int256(0))) netMismatch = true;
    }
}
