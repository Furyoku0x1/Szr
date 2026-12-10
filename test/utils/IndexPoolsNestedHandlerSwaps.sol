// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { NestedHandlerBase, NSnap } from "./IndexPoolsNestedHandlerBase.sol";

/// What a swap's checks need to remember from before it ran.
struct NRun {
    address actor;
    address recipient;
    uint256 mask;
    uint256[] ins;
    uint256[] outs;
    uint256[7] contractBefore;
    uint256[7] actorBefore;
    uint256[7] recipientBefore;
    uint256[7] owedBefore;
    uint256[8][6] storedBefore;
}

/// @dev Swap actions of the nested suite: step building, the inner-after-share prediction
/// made here (not read from the contract), and the ghost and net-settlement checks.
abstract contract NestedSwapHandler is NestedHandlerBase {
    using FixedPointMathLib for uint256;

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

    function _randomPair(uint256 id, uint256 seed)
        internal
        view
        returns (uint256 posIn, uint256 posOut)
    {
        uint256 count = poolTokens[id].length;
        posIn = seed % count;
        posOut = (posIn + 1 + (seed >> 8) % (count - 1)) % count;
    }

    /// A step on outer pool `id` that moves the share at own index `at`, in or out.
    function _shareStep(uint256 id, uint256 at, bool shareIn, uint256 seed, uint256 amount)
        internal
        view
        returns (IndexPools.Step memory)
    {
        uint256 count = poolTokens[id].length;
        uint256 other = (at + 1 + seed % (count - 1)) % count;
        if (shareIn) return _step(id, at, other, amount, true);
        return _step(id, other, at, amount, true);
    }

    /// The own index in outer pool `id` of the `nth` share it holds (wrapping).
    function _shareAt(uint256 id, uint256 nth) internal view returns (uint256 found) {
        uint256 total;
        for (uint256 k; k < poolTokens[id].length; k++) {
            if (innerId[id][k] != 0) total++;
        }
        uint256 want = nth % total;
        uint256 seen;
        for (uint256 k; k < poolTokens[id].length; k++) {
            if (innerId[id][k] == 0) continue;
            if (seen == want) return k;
            seen++;
        }
    }

    function _walk(uint256 seed, uint256 amount, uint256 length, bool cyclic)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](length);
        uint256 id = 1 + seed % POOLS;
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

    // ---------------------------------------------------------------- the rule, restated

    /// True if some step is on a pool whose share an earlier step moved (spec rule 6).
    function _violates(IndexPools.Step[] memory steps) internal view returns (bool) {
        for (uint256 i = 1; i < steps.length; i++) {
            for (uint256 j; j < i; j++) {
                uint256 inId = shareId[steps[j].tokenIn];
                uint256 outId = shareId[steps[j].tokenOut];
                if (inId == steps[i].id) return true;
                if (outId == steps[i].id) return true;
            }
        }
        return false;
    }

    function _maskOf(IndexPools.Step[] memory steps) internal view returns (uint256 mask) {
        for (uint256 i; i < steps.length; i++) {
            mask |= 1 << steps[i].id;
            mask |= _shareMask(steps[i].tokenIn);
            mask |= _shareMask(steps[i].tokenOut);
        }
    }

    // ---------------------------------------------------------------- running a swap

    /// Hooks for the concrete handler: top up `who` with `amount` shares of pool `id`.
    function _ensureShare(address who, address token, uint256 amount)
        internal
        virtual
        returns (bool);

    /// Tops the actor up with every share a swap pulls: the sum over steps taking it in.
    function _ensureInputs(IndexPools.Step[] memory steps, address actor)
        internal
        returns (bool)
    {
        for (uint256 i; i < steps.length; i++) {
            if (shareId[steps[i].tokenIn] == 0) continue;
            uint256 total;
            for (uint256 j; j < steps.length; j++) {
                if (steps[j].tokenIn != steps[i].tokenIn) continue;
                if (steps[j].amount == pools.CHAIN()) continue;
                total += steps[j].exactIn ? steps[j].amount : _quoteIn(steps[j]);
            }
            if (!_ensureShare(actor, steps[i].tokenIn, total)) return false;
        }
        return true;
    }

    function _quoteIn(IndexPools.Step memory step) internal view returns (uint256 amountIn) {
        try pools.quoteSwap(step.id, step.tokenIn, step.tokenOut, step.amount, false) returns (
            uint256 quoted, uint256
        ) {
            return quoted;
        } catch {
            return 0;
        }
    }

    function _runSwap(
        IndexPools.Step[] memory steps,
        address actor,
        uint256 who,
        uint256 action
    ) internal {
        if (!_ensureInputs(steps, actor)) return _skip(action);
        NRun memory r;
        r.actor = actor;
        r.recipient = who & 1 == 0 ? actor : _actor(who >> 1);
        r.mask = _maskOf(steps);
        _capture(r);
        NSnap memory before = _snap();
        bool predicted = _violates(steps);
        address recipient = r.recipient;
        vm.prank(actor);
        try pools.swap(steps, recipient, FAR) returns (
            uint256[] memory ins, uint256[] memory outs
        ) {
            if (predicted) orderBroken = true;
            r.ins = ins;
            r.outs = outs;
            _verifyRun(steps, r, before);
            _count(steps, action);
            _ok(action);
        } catch (bytes memory err) {
            _swapRefused(action, err, predicted);
        }
    }

    function _swapRefused(uint256 action, bytes memory err, bool predicted) internal {
        bytes4 selector = err.length < 4 ? bytes4(0) : bytes4(err);
        bool isOrder = selector == IndexPoolsState.InnerAfterShare.selector;
        if (isOrder != predicted) orderBroken = true;
        if (isOrder) {
            calls[action]++;
            reverts[action]++;
            totalCalls++;
            refusedBy[selector]++;
            return;
        }
        _refused(action, err, true);
    }

    function _count(IndexPools.Step[] memory steps, uint256 action) internal {
        bool mixed;
        for (uint256 i; i < steps.length; i++) {
            if (_movesShare(steps[i])) shareSwaps++;
            if (_after(steps, i)) mixed = true;
            if (i == 0) continue;
            if (shareId[steps[i].tokenIn] == 0) continue;
            if (steps[i - 1].tokenOut == steps[i].tokenIn) chainedViaShare++;
        }
        if (mixed) mixedBeforeShare++;
        if (action != A_CYCLE) return;
        if (steps[steps.length - 1].tokenOut == steps[0].tokenIn) closedCycles++;
    }

    function _movesShare(IndexPools.Step memory step) internal view returns (bool) {
        if (shareId[step.tokenIn] != 0) return true;
        return shareId[step.tokenOut] != 0;
    }

    /// True if `steps[i]` moves a share whose own pool was traded by an earlier step.
    function _after(IndexPools.Step[] memory steps, uint256 i) internal view returns (bool) {
        uint256 inId = shareId[steps[i].tokenIn];
        uint256 outId = shareId[steps[i].tokenOut];
        for (uint256 j; j < i; j++) {
            if (inId != 0) {
                if (steps[j].id == inId) return true;
            }
            if (outId != 0) {
                if (steps[j].id == outId) return true;
            }
        }
        return false;
    }

    function _capture(NRun memory r) internal view {
        for (uint256 t; t < UNI; t++) {
            address token = uni[t];
            r.contractBefore[t] = _balanceOf(token, address(pools));
            r.actorBefore[t] = _balanceOf(token, r.actor);
            r.recipientBefore[t] = _balanceOf(token, r.recipient);
            r.owedBefore[t] = pools.owed(token);
        }
        for (uint256 id = 1; id <= POOLS; id++) {
            uint256[] memory bal = pools.balances(id);
            for (uint256 k; k < bal.length; k++) {
                r.storedBefore[id][k] = bal[k];
            }
        }
    }

    function _verifyRun(IndexPools.Step[] memory steps, NRun memory r, NSnap memory before)
        internal
    {
        int256[8][6] memory expected;
        int256[7] memory expectedOwed;
        _bookSteps(steps, r, expected, expectedOwed);
        _checkBooks(r, expected);
        _checkOwed(r, expectedOwed);
        _checkNet(steps, r);
        _verify(before, r.mask, K_RISE, address(0), address(0));
    }

    /// Works each step's fee and cut out from the amounts the swap returned, books the
    /// credited fees into the ghosts and the expected change of every stored balance.
    function _bookSteps(
        IndexPools.Step[] memory steps,
        NRun memory r,
        int256[8][6] memory expected,
        int256[7] memory expectedOwed
    ) internal {
        for (uint256 i; i < steps.length; i++) {
            IndexPools.Step memory step = steps[i];
            uint256 id = step.id;
            uint256 fee = _paidFee(steps, r, i);
            uint256 cut = fee * 1500 / 10_000;
            swapCredit[id][step.tokenIn] += fee - cut;
            expectedOwed[_uniIndex(step.tokenIn)] += int256(cut);
            owedGhost[step.tokenIn] += cut;
            expected[id][_pos(id, step.tokenIn)] += int256(r.ins[i] - fee);
            expected[id][_pos(id, step.tokenOut)] -= int256(r.outs[i]);
        }
    }

    /// An exact-in step's fee is `amountIn * fee` rounded up. An exact-out step is always
    /// alone (single swap), so its fee is read from the change of the stored balance and
    /// must lie within two wei of `amountIn * fee`.
    function _paidFee(IndexPools.Step[] memory steps, NRun memory r, uint256 i)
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

    function _checkBooks(NRun memory r, int256[8][6] memory expected) internal {
        for (uint256 id = 1; id <= POOLS; id++) {
            uint256[] memory bal = pools.balances(id);
            for (uint256 k; k < bal.length; k++) {
                int256 want = int256(r.storedBefore[id][k]) + expected[id][k];
                if (int256(bal[k]) != want) bookMismatch = true;
            }
        }
    }

    function _checkOwed(NRun memory r, int256[7] memory expectedOwed) internal {
        for (uint256 t; t < UNI; t++) {
            int256 want = int256(r.owedBefore[t]) + expectedOwed[t];
            if (int256(pools.owed(uni[t])) != want) owedWrong = true;
        }
    }

    /// The contract's balance of each token (shares included) moves by the net of the steps,
    /// the caller pays only a net amount owed, and the recipient gets only a net amount due.
    function _checkNet(IndexPools.Step[] memory steps, NRun memory r) internal {
        for (uint256 t; t < UNI; t++) {
            int256 net;
            for (uint256 i; i < steps.length; i++) {
                if (steps[i].tokenIn == uni[t]) net += int256(r.ins[i]);
                if (steps[i].tokenOut == uni[t]) net -= int256(r.outs[i]);
            }
            uint256 balance = _balanceOf(uni[t], address(pools));
            if (int256(balance) != int256(r.contractBefore[t]) + net) netMismatch = true;
            _checkParties(r, t, net);
        }
    }

    function _checkParties(NRun memory r, uint256 t, int256 net) internal {
        int256 actorMove = int256(_balanceOf(uni[t], r.actor)) - int256(r.actorBefore[t]);
        if (r.actor == r.recipient) {
            if (actorMove != -net) netMismatch = true;
            return;
        }
        int256 recipientMove =
            int256(_balanceOf(uni[t], r.recipient)) - int256(r.recipientBefore[t]);
        if (actorMove != (net > 0 ? -net : int256(0))) netMismatch = true;
        if (recipientMove != (net < 0 ? -net : int256(0))) netMismatch = true;
    }
}
