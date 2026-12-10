// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { INestedIndexPools } from "./IndexPoolsNestedWorld.sol";
import { NSnap, NestedHolder } from "./IndexPoolsNestedHandlerBase.sol";
import { NestedSwapHandler } from "./IndexPoolsNestedHandlerSwaps.sol";

/// @dev Join, exit, swap, donate, collect, transfer, claim, protocol, time and dust actions of
/// the nested suite. Inputs are bounded so calls rarely revert; refusals are caught and counted
/// and a refusal of anything but a swap is a failure the invariants report.
contract NestedHandler is NestedSwapHandler {
    constructor(
        INestedIndexPools pools_,
        address[] memory toks_,
        address[] memory actors_,
        NestedHolder sink_,
        address flasher_,
        address creator_
    ) {
        pools = pools_;
        sink = sink_;
        flasher = flasher_;
        toks = toks_;
        actors = actors_;
        for (uint256 index; index < actors_.length; index++) {
            holders.push(actors_[index]);
        }
        holders.push(address(sink_));
        holders.push(flasher_);
        holders.push(pools_.DEAD());
        holders.push(creator_);
        holders.push(pools_.protocol());
        for (uint256 id = 1; id <= POOLS; id++) {
            _loadPool(id);
        }
        for (uint256 index; index < toks_.length; index++) {
            uni.push(toks_[index]);
        }
        uni.push(shareOf[1]);
        uni.push(shareOf[2]);
    }

    function _loadPool(uint256 id) internal {
        address[] memory list = pools.tokens(id);
        for (uint256 k; k < list.length; k++) {
            poolTokens[id].push(list[k]);
            poolsOf[list[k]].push(id);
            uint256 inner = pools.idOf(list[k]);
            innerId[id][k] = inner;
            if (inner != 0) outerMask[inner] |= 1 << id;
        }
        address[] memory fees = pools.feeTokens(id);
        for (uint256 k; k < fees.length; k++) {
            feeToks[id].push(fees[k]);
        }
        poolFee[id] = pools.pool(id).swapFee;
        shareOf[id] = pools.pool(id).share;
        shareId[shareOf[id]] = id;
        supplyFloor[id] = pools.totalSupply(id) / 100;
    }

    // ---------------------------------------------------------------- inputs

    /// Tops `who` up to `amount` of the share `token` by joining its pool.
    function _ensureShare(address who, address token, uint256 amount)
        internal
        override
        returns (bool)
    {
        uint256 held = _balanceOf(token, who);
        if (held >= amount) return true;
        uint256 id = shareId[token];
        uint256[] memory maxIn = _maxes(id);
        vm.prank(who);
        try pools.join(id, amount - held, maxIn, FAR) {
            holdersJoinedInner++;
            return true;
        } catch {
            return false;
        }
    }

    function _maxes(uint256 id) internal view returns (uint256[] memory list) {
        list = new uint256[](poolTokens[id].length);
        for (uint256 k; k < list.length; k++) {
            list[k] = FAR;
        }
    }

    function _ensureJoin(address who, uint256 id, uint256 shares) internal returns (bool) {
        uint256[] memory preview = pools.previewJoin(id, shares);
        for (uint256 k; k < preview.length; k++) {
            if (shareId[poolTokens[id][k]] == 0) continue;
            if (!_ensureShare(who, poolTokens[id][k], preview[k])) return false;
        }
        return true;
    }

    // ---------------------------------------------------------------- join and exit

    function join(uint256 seed, uint256 shares) external {
        uint256 id = 1 + seed % POOLS;
        address actor = _actor(seed >> 8);
        shares = _size(pools.totalSupply(id) / 8, shares, 10_000);
        if (!_ensureJoin(actor, id, shares)) return _skip(A_JOIN);
        uint256[] memory maxIn = _maxes(id);
        uint256[] memory preview = pools.previewJoin(id, shares);
        uint256[] memory held = _holdings(actor, id);
        NSnap memory before = _snap();
        vm.prank(actor);
        try pools.join(id, shares, maxIn, FAR) {
            _verify(before, _hashMask(id, true), K_STILL, address(0), address(0));
            _checkMoved(actor, id, held, preview, true);
            _ok(A_JOIN);
        } catch (bytes memory err) {
            _refused(A_JOIN, err, false);
        }
    }

    function exit(uint256 seed, uint256 shares) external {
        _exit(A_EXIT, seed, shares, 0);
    }

    function exitDeferring(uint256 seed, uint256 shares, uint256 deferMask) external {
        _exit(A_EXIT_DEFER, seed, shares, 1 + deferMask % 127);
    }

    function _exit(uint256 action, uint256 seed, uint256 shares, uint256 deferMask) internal {
        uint256 id = 1 + seed % POOLS;
        address actor = _actor(seed >> 8);
        uint256 supply = pools.totalSupply(id);
        uint256 floor = supplyFloor[id];
        uint256 room = supply > floor ? supply - floor : 0;
        uint256 limit = _min(_balanceOf(shareOf[id], actor), room);
        if (limit == 0) return _skip(action);
        shares = _size(limit, shares, 10_000);
        address[] memory deferring = _subset(id, deferMask);
        if (_hasShare(deferring)) {
            return _refuseShareDeferred(action, actor, id, shares, deferring);
        }
        uint256[] memory preview = pools.previewExit(id, shares);
        uint256[] memory held = _holdings(actor, id);
        NSnap memory before = _snap();
        if (!_exitAs(action, actor, id, shares, deferring)) return;
        _bookDeferred(id, deferring, preview);
        _verify(before, _hashMask(id, true), K_STILL, address(0), address(0));
        _checkMoved(actor, id, held, preview, false);
        _ok(action);
    }

    function _exitAs(
        uint256 action,
        address actor,
        uint256 id,
        uint256 shares,
        address[] memory deferring
    ) internal returns (bool ok) {
        uint256[] memory minOut = new uint256[](poolTokens[id].length);
        vm.prank(actor);
        try pools.exit(id, shares, minOut, deferring, FAR) {
            return true;
        } catch (bytes memory err) {
            _refused(action, err, false);
        }
    }

    function _hasShare(address[] memory list) internal view returns (bool) {
        for (uint256 i; i < list.length; i++) {
            if (pools.idOf(list[i]) != 0) return true;
        }
        return false;
    }

    /// Deferring an inner share is refused, whatever else the exit would do.
    function _refuseShareDeferred(
        uint256 action,
        address actor,
        uint256 id,
        uint256 shares,
        address[] memory deferring
    ) internal {
        uint256[] memory minOut = new uint256[](poolTokens[id].length);
        vm.prank(actor);
        vm.expectRevert(IndexPoolsState.ShareDeferred.selector);
        pools.exit(id, shares, minOut, deferring, FAR);
        _skip(action);
    }

    function _bookDeferred(uint256 id, address[] memory deferring, uint256[] memory preview)
        internal
    {
        for (uint256 k; k < preview.length; k++) {
            address token = poolTokens[id][k];
            if (_has(deferring, token)) deferredGhost[token] += preview[k];
        }
    }

    function _has(address[] memory list, address token) internal pure returns (bool) {
        for (uint256 i; i < list.length; i++) {
            if (list[i] == token) return true;
        }
        return false;
    }

    /// What a join took from the actor, or an exit gave to it (paid or deferred), equals the
    /// preview, shares of inner pools included.
    function _checkMoved(
        address actor,
        uint256 id,
        uint256[] memory held,
        uint256[] memory preview,
        bool joined
    ) internal {
        uint256[] memory now_ = _holdings(actor, id);
        for (uint256 k; k < held.length; k++) {
            if (joined) {
                if (held[k] - now_[k] != preview[k]) joinExitWrong = true;
            } else if (now_[k] - held[k] != preview[k]) {
                joinExitWrong = true;
            }
        }
    }

    function _holdings(address actor, uint256 id) internal view returns (uint256[] memory out) {
        out = new uint256[](poolTokens[id].length);
        for (uint256 k; k < out.length; k++) {
            address token = poolTokens[id][k];
            out[k] = _balanceOf(token, actor) + pools.deferred(actor, token);
        }
    }

    // ---------------------------------------------------------------- swaps

    function swapSingle(uint256 seed, uint256 amount, bool exactIn) external {
        uint256 id = 1 + seed % POOLS;
        (uint256 posIn, uint256 posOut) = _randomPair(id, seed >> 8);
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = _step(id, posIn, posOut, amount, exactIn);
        _runSwap(steps, _actor(seed >> 24), seed >> 40, A_SWAP);
    }

    /// Two pools at once: B1 and B2 on the same pair, or A1 and A2 both taking or both
    /// giving S_B1 (different partners), or one taking and one giving it.
    function swapSplit(uint256 seed, uint256 first, uint256 second) external {
        uint256 mode = seed % 3;
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        if (mode == 0) {
            address tokenIn = toks[1 + (seed >> 4) % 2];
            address tokenOut = toks[1 + (1 + (seed >> 4)) % 2];
            steps[0] = _stepFor(1, tokenIn, tokenOut, first, true);
            steps[1] = _stepFor(2, tokenIn, tokenOut, second, (seed >> 8) % 2 == 0);
        } else {
            bool inA = mode == 1;
            steps[0] = _shareStep(3, _firstShareOf(3, 1), inA, seed >> 4, first);
            steps[1] =
                _shareStep(4, _firstShareOf(4, 1), (seed >> 8) % 2 == 0, seed >> 9, second);
        }
        _runSwap(steps, _actor(seed >> 16), seed >> 32, A_SPLIT);
    }

    /// The own index in outer pool `id` of the share of inner pool `inner`.
    function _firstShareOf(uint256 id, uint256 inner) internal view returns (uint256) {
        for (uint256 k; k < poolTokens[id].length; k++) {
            if (innerId[id][k] == inner) return k;
        }
        revert("no such share");
    }

    function swapChain(uint256 seed, uint256 amount, uint256 length) external {
        length = 2 + length % 3;
        IndexPools.Step[] memory steps = _walk(seed, amount, length, false);
        _runSwap(steps, _actor(seed >> 100), seed >> 120, A_CHAIN);
    }

    function swapCycle(uint256 seed, uint256 amount, uint256 length) external {
        length = 2 + length % 3;
        IndexPools.Step[] memory steps = _walk(seed, amount, length, true);
        _runSwap(steps, _actor(seed >> 100), seed >> 120, A_CYCLE);
    }

    /// Steps of an inner pool BEFORE steps that move its share (allowed), outer-only splits,
    /// and now and then an inner step after a share step (predicted to revert).
    function swapMixed(uint256 seed, uint256 amount, uint256 mode) external {
        IndexPools.Step[] memory steps = _mixed(seed, amount, mode % 5);
        _runSwap(steps, _actor(seed >> 100), seed >> 120, A_MIXED);
    }

    function _mixed(uint256 seed, uint256 amount, uint256 mode)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        if (mode == 1) return _mixedFour(seed, amount);
        if (mode == 2) {
            steps = new IndexPools.Step[](2);
            steps[0] = _shareStep(3, _firstShareOf(3, 1), true, seed >> 16, amount);
            steps[1] = _shareStep(4, _firstShareOf(4, 1), false, seed >> 20, amount >> 3);
            return steps;
        }
        return _mixedPair(seed, amount, mode == 3);
    }

    /// An inner pool step, then a step on an outer pool moving that inner pool's share and,
    /// when `again`, another inner step after it (predicted to revert).
    function _mixedPair(uint256 seed, uint256 amount, bool again)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        uint256 outer = 3 + seed % 2;
        uint256 inner = outer == 3 ? 1 + (seed >> 4) % 2 : 1;
        (uint256 posIn, uint256 posOut) = _randomPair(inner, seed >> 8);
        steps = new IndexPools.Step[](again ? 3 : 2);
        steps[0] = _step(inner, posIn, posOut, amount, true);
        uint256 at = _firstShareOf(outer, inner);
        steps[1] = _shareStep(outer, at, (seed >> 12) % 2 == 0, seed >> 16, amount >> 1);
        if (again) steps[2] = _step(inner, posOut, posIn, amount >> 5, true);
    }

    /// B1 then B2 then S_B1 in on A1 and S_B1 out on A2.
    function _mixedFour(uint256 seed, uint256 amount)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](4);
        (uint256 p1, uint256 q1) = _randomPair(1, seed >> 8);
        (uint256 p2, uint256 q2) = _randomPair(2, seed >> 16);
        steps[0] = _step(1, p1, q1, amount, true);
        steps[1] = _step(2, p2, q2, amount >> 1, true);
        steps[2] = _shareStep(3, _firstShareOf(3, 1), true, seed >> 24, amount >> 2);
        steps[3] = _shareStep(4, _firstShareOf(4, 1), false, seed >> 28, amount >> 3);
    }

    // ---------------------------------------------------------------- donate

    function donate(uint256 seed, uint256 amount) external {
        uint256 id = 1 + seed % POOLS;
        uint256 pos = (seed >> 16) % poolTokens[id].length;
        if (_donateAs(_actor(seed >> 8), id, pos, amount)) _ok(A_DONATE);
    }

    function _donateAs(address actor, uint256 id, uint256 pos, uint256 amount)
        internal
        returns (bool)
    {
        address token = poolTokens[id][pos];
        amount = _size(pools.balances(id)[pos], amount, 1000);
        if (!_ensureShare(actor, token, shareId[token] == 0 ? 0 : amount)) {
            _skip(A_DONATE);
            return false;
        }
        uint256 owedBefore = pools.owed(token);
        NSnap memory before = _snap();
        vm.prank(actor);
        try pools.donate(id, token, amount) {
            uint256 cut = amount * 3000 / 10_000;
            donated[id][token] += amount - cut;
            owedGhost[token] += cut;
            if (pools.owed(token) != owedBefore + cut) owedWrong = true;
            uint256 mask = _hashMask(id, false) | _shareMask(token);
            _verify(before, mask, K_STILL, address(0), address(0));
            return true;
        } catch (bytes memory err) {
            _refused(A_DONATE, err, false);
            return false;
        }
    }

    // ---------------------------------------------------------------- collect

    function collect(uint256 seed, uint256 listMask, bool twice) external {
        uint256 id = 1 + seed % POOLS;
        address actor = _actor(seed >> 8);
        address[] memory list = _feeSubset(id, listMask);
        if (twice) list = _doubled(list);
        uint256[] memory due = pools.earned(id, actor);
        uint256[] memory had = _balancesOf(list, actor);
        NSnap memory before = _snap();
        vm.prank(actor);
        try pools.collect(id, list) returns (uint256[] memory amounts) {
            _afterCollect(id, actor, list, due, amounts, had);
            _verify(before, _hashMask(id, true), K_COLLECT, actor, address(0));
            _ok(A_COLLECT);
        } catch (bytes memory err) {
            _refused(A_COLLECT, err, false);
        }
    }

    function _afterCollect(
        uint256 id,
        address actor,
        address[] memory list,
        uint256[] memory due,
        uint256[] memory amounts,
        uint256[] memory had
    ) internal {
        uint256[] memory left = pools.earned(id, actor);
        uint256[] memory now_ = _balancesOf(list, actor);
        for (uint256 i; i < list.length; i++) {
            uint256 at = _feePos(id, list[i]);
            bool first = _firstOf(list, i);
            collected[id][list[i]] += amounts[i];
            if (left[at] != 0) collectWrong = true;
            if (first) {
                if (amounts[i] != due[at]) collectWrong = true;
                if (now_[i] != had[i] + amounts[i]) collectWrong = true;
                if (amounts[i] != 0) _countPass(id, list[i]);
            } else if (amounts[i] != 0) {
                collectWrong = true;
            }
        }
    }

    /// Counts a collect that paid an inner pool's token out of an outer pool.
    function _countPass(uint256 id, address token) internal {
        for (uint256 k; k < 8; k++) {
            uint256 inner = innerId[id][k];
            if (inner == 0) continue;
            if (_pos(inner, token) != type(uint256).max) {
                passCollects++;
                return;
            }
        }
    }

    function _feePos(uint256 id, address token) internal view returns (uint256) {
        for (uint256 k; k < feeToks[id].length; k++) {
            if (feeToks[id][k] == token) return k;
        }
        revert("not a fee token");
    }

    function _balancesOf(address[] memory list, address who)
        internal
        view
        returns (uint256[] memory out)
    {
        out = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            out[i] = _balanceOf(list[i], who);
        }
    }

    function _feeSubset(uint256 id, uint256 mask) internal view returns (address[] memory out) {
        uint256 count = feeToks[id].length;
        mask = 1 + mask % ((1 << count) - 1);
        uint256 size;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) != 0) size++;
        }
        out = new address[](size);
        uint256 at;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) != 0) out[at++] = feeToks[id][k];
        }
    }

    function _subset(uint256 id, uint256 mask) internal view returns (address[] memory out) {
        uint256 count = poolTokens[id].length;
        uint256 size;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) != 0) size++;
        }
        out = new address[](size);
        uint256 at;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) != 0) out[at++] = poolTokens[id][k];
        }
    }

    function _doubled(address[] memory list) internal pure returns (address[] memory out) {
        out = new address[](list.length + 1);
        for (uint256 i; i < list.length; i++) {
            out[i] = list[i];
        }
        out[list.length] = list[0];
    }

    function _firstOf(address[] memory list, uint256 at) internal pure returns (bool) {
        for (uint256 i; i < at; i++) {
            if (list[i] == list[at]) return false;
        }
        return true;
    }
}
