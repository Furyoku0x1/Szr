// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IIndexPools } from "./IndexPoolsWorld.sol";
import { IndexPoolsSink, Snap } from "./IndexPoolsHandlerBase.sol";
import { IndexPoolsSwapHandler } from "./IndexPoolsSwapHandler.sol";

/// @dev The fuzzed actions of the singleton's invariant suite on four pools that share five
/// tokens. Inputs are bounded so calls do not revert; a refusal is caught and counted, and a
/// refusal of anything but a swap is a failure the invariants report.
contract IndexPoolsHandler is IndexPoolsSwapHandler {
    /// Mask of pools 1 to 4: time moves them all.
    uint256 internal constant ALL_POOLS = 0x1e;

    constructor(
        IIndexPools pools_,
        address[] memory toks_,
        address[] memory actors_,
        IndexPoolsSink sink_
    ) {
        pools = pools_;
        sink = sink_;
        toks = toks_;
        actors = actors_;
        for (uint256 index; index < actors_.length; index++) {
            holders.push(actors_[index]);
        }
        holders.push(address(sink_));
        holders.push(pools_.DEAD());
        for (uint256 id = 1; id <= POOLS; id++) {
            _loadPool(id);
        }
    }

    function _loadPool(uint256 id) internal {
        address[] memory list = pools.tokens(id);
        uint256[] memory weights = pools.weights(id);
        for (uint256 k; k < list.length; k++) {
            poolTokens[id].push(list[k]);
            poolWeights[id].push(weights[k]);
            poolScale[id].push(10 ** (18 - ERC20(list[k]).decimals()));
            poolsOf[list[k]].push(id);
        }
        poolFee[id] = pools.pool(id).swapFee;
        supplyFloor[id] = pools.totalSupply(id) / 100;
    }

    // ---------------------------------------------------------------- join and exit

    function join(uint256 seed, uint256 shares) external {
        uint256 id = _id(seed);
        address actor = _actor(seed >> 8);
        uint256[] memory maxIn = _maxes(id);
        shares = _size(pools.totalSupply(id) / 8, shares, 10_000);
        uint256[] memory preview = pools.previewJoin(id, shares);
        uint256[] memory held = _holdings(actor, id);
        Snap memory before = _snap();
        vm.prank(actor);
        try pools.join(id, shares, maxIn, FAR) {
            _verify(before, 1 << id, K_STILL, address(0), address(0));
            _checkPerShare(before, _snap(), id);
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
        _exit(A_EXIT_DEFER, seed, shares, 1 + deferMask % 15);
    }

    function _exit(uint256 action, uint256 seed, uint256 shares, uint256 deferMask) internal {
        uint256 id = _id(seed);
        address actor = _sender(seed >> 8);
        uint256 supply = pools.totalSupply(id);
        uint256 floor = supplyFloor[id];
        uint256 room = supply > floor ? supply - floor : 0;
        uint256 limit = _min(_share(id).balanceOf(actor), room);
        if (limit == 0) return _skip(action);
        shares = _size(limit, shares, 10_000);
        address[] memory deferring = _subset(id, deferMask);
        uint256[] memory preview = pools.previewExit(id, shares);
        uint256[] memory held = _holdings(actor, id);
        Snap memory before = _snap();
        if (!_exitAs(action, actor, id, shares, deferring)) return;
        _bookDeferred(id, deferring, preview);
        _verify(before, 1 << id, K_STILL, address(0), address(0));
        _checkPerShare(before, _snap(), id);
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

    /// What a join took from the actor, or an exit gave to it (as a token or as a deferred
    /// credit), equals what the preview said.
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

    /// The actor's balance of each of the pool's tokens plus its deferred credit.
    function _holdings(address actor, uint256 id) internal view returns (uint256[] memory out) {
        out = new uint256[](poolTokens[id].length);
        for (uint256 k; k < out.length; k++) {
            address token = poolTokens[id][k];
            out[k] = _balanceOf(token, actor) + pools.deferred(actor, token);
        }
    }

    // ---------------------------------------------------------------- donate, collect, claim

    function donate(uint256 seed, uint256 amount) external {
        uint256 id = _id(seed);
        address actor = _actor(seed >> 8);
        uint256 pos = (seed >> 16) % poolTokens[id].length;
        address token = poolTokens[id][pos];
        amount = _size(pools.balances(id)[pos], amount, 1000);
        uint256 owedBefore = pools.owed(token);
        Snap memory before = _snap();
        vm.prank(actor);
        try pools.donate(id, token, amount) {
            uint256 cut = amount * 3000 / 10_000;
            donated[id][token] += amount - cut;
            owedGhost[token] += cut;
            if (pools.owed(token) != owedBefore + cut) owedWrong = true;
            _verify(before, 1 << id, K_STILL, address(0), address(0));
            _ok(A_DONATE);
        } catch (bytes memory err) {
            _refused(A_DONATE, err, false);
        }
    }

    function collect(uint256 seed, uint256 listMask, bool twice) external {
        uint256 id = _id(seed);
        address actor = _actor(seed >> 8);
        address[] memory list = _subset(id, 1 + listMask % 15);
        if (twice) list = _doubled(list);
        uint256[] memory due = pools.earned(id, actor);
        uint256 balance = _sum(list, actor);
        Snap memory before = _snap();
        vm.prank(actor);
        try pools.collect(id, list) returns (uint256[] memory amounts) {
            _afterCollect(id, actor, list, due, amounts, balance);
            _verify(before, 1 << id, K_COLLECT, actor, address(0));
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
        uint256 balance
    ) internal {
        uint256 total;
        uint256[] memory left = pools.earned(id, actor);
        for (uint256 i; i < list.length; i++) {
            collected[id][list[i]] += amounts[i];
            total += amounts[i];
            uint256 pos = _pos(id, list[i]);
            if (left[pos] != 0) collectWrong = true;
            bool first = _firstOf(list, i);
            if (first) {
                if (amounts[i] != due[pos]) collectWrong = true;
            } else if (amounts[i] != 0) {
                collectWrong = true;
            }
        }
        if (_sum(list, actor) != balance + total) collectWrong = true;
    }

    function claim(uint256 seed, bool toOther) external {
        address actor = _actor(seed);
        address token = toks[(seed >> 8) % toks.length];
        address recipient = toOther ? _actor(seed >> 16) : actor;
        uint256 owed = pools.deferred(actor, token);
        uint256 had = _balanceOf(token, recipient);
        Snap memory before = _snap();
        vm.prank(actor);
        try pools.claim(token, recipient) returns (uint256 paid) {
            deferredGhost[token] -= paid;
            if (paid != owed) claimWrong = true;
            if (_balanceOf(token, recipient) != had + paid) claimWrong = true;
            if (pools.deferred(actor, token) != 0) claimWrong = true;
            _verify(before, 0, K_STILL, address(0), address(0));
            _ok(A_CLAIM);
        } catch (bytes memory err) {
            _refused(A_CLAIM, err, false);
        }
    }

    function payProtocol(uint256 seed) external {
        address token = toks[seed % toks.length];
        uint256 owed = pools.owed(token);
        uint256 had = _balanceOf(token, pools.protocol());
        Snap memory before = _snap();
        try pools.payProtocol(token) returns (uint256 paid) {
            owedGhost[token] = 0;
            if (paid != owed) protocolWrong = true;
            if (pools.owed(token) != 0) protocolWrong = true;
            if (_balanceOf(token, pools.protocol()) != had + paid) protocolWrong = true;
            _verify(before, 0, K_STILL, address(0), address(0));
            _ok(A_PAY);
        } catch (bytes memory err) {
            _refused(A_PAY, err, false);
        }
    }

    // ---------------------------------------------------------------- share transfers

    function transferShares(uint256 seed, uint256 amount, uint256 mode) external {
        (uint256 id, address from, address to, uint256 value) = _plan(seed, amount, mode);
        if (value == 0) {
            if (mode % 6 != 5) return _skip(A_TRANSFER);
        }
        Snap memory before = _snap();
        _mark(id, from, value);
        if (!_sendShares(id, from, to, value)) return;
        _verify(before, 1 << id, K_TRANSFER, from, to);
        _ok(A_TRANSFER);
    }

    function transferSharesFrom(uint256 seed, uint256 amount, uint256 mode) external {
        (uint256 id, address from, address to, uint256 value) = _plan(seed, amount, mode);
        address spender = _actor(seed >> 100);
        if (value == 0) {
            if (mode % 6 != 5) return _skip(A_TRANSFER_FROM);
        }
        _approveShares(id, from, spender, value);
        Snap memory before = _snap();
        _mark(id, from, value);
        ERC20 share = _share(id);
        vm.prank(spender);
        try share.transferFrom(from, to, value) {
            _verify(before, 1 << id, K_TRANSFER, from, to);
            _ok(A_TRANSFER_FROM);
        } catch (bytes memory err) {
            _refused(A_TRANSFER_FROM, err, false);
        }
    }

    /// A pool, a sender and receiver among the actors and the sink (self-sends included),
    /// and an amount: none, all, half, or random.
    function _plan(uint256 seed, uint256 amount, uint256 mode)
        internal
        view
        returns (uint256 id, address from, address to, uint256 value)
    {
        id = _id(seed);
        from = _sender(seed >> 8);
        to = _sender(seed >> 16);
        uint256 held = _share(id).balanceOf(from);
        uint256 kind = mode % 6;
        if (kind == 0) value = held;
        if (kind == 1) value = held / 2;
        if (kind == 2) value = held / 3;
        if (kind == 3) value = _size(held, amount, 10_000);
        if (kind == 4) value = _size(held, amount, 100);
        if (held == 0) value = 0;
    }

    function _mark(uint256 id, address from, uint256 value) internal {
        moveId = id;
        moveBalance = _share(id).balanceOf(from);
        moveAmount = value;
    }

    function _sendShares(uint256 id, address from, address to, uint256 value)
        internal
        returns (bool ok)
    {
        ERC20 share = _share(id);
        if (from == address(sink)) {
            try sink.send(address(share), to, value) {
                return true;
            } catch (bytes memory err) {
                _refused(A_TRANSFER, err, false);
                return false;
            }
        }
        vm.prank(from);
        try share.transfer(to, value) {
            return true;
        } catch (bytes memory err) {
            _refused(A_TRANSFER, err, false);
        }
    }

    function _approveShares(uint256 id, address from, address spender, uint256 value) internal {
        ERC20 share = _share(id);
        if (from == address(sink)) return sink.approveTo(address(share), spender, value);
        vm.prank(from);
        share.approve(spender, value);
    }

    // ---------------------------------------------------------------- time and dust

    function warp(uint256 seed, uint256 span) external {
        uint256 unit = seed % 4 == 0 ? 1 : seed % 4 == 1 ? 60 : seed % 4 == 2 ? 3600 : 86_400;
        Snap memory before = _snap();
        vm.warp(block.timestamp + 1 + span % (unit * 24));
        _verify(before, ALL_POOLS, K_RISE, address(0), address(0));
        _ok(A_WARP);
    }

    /// Tokens sent straight to the contract change nothing it books.
    function dust(uint256 seed, uint256 amount) external {
        address token = toks[seed % toks.length];
        address actor = _actor(seed >> 8);
        amount = 1 + amount % (10 ** (1 + (seed >> 16) % 20));
        Snap memory before = _snap();
        vm.prank(actor);
        try ERC20(token).transfer(address(pools), amount) {
            dusted[token] += amount;
            Snap memory later = _verify(before, 0, K_STILL, address(0), address(0));
            if (before.globalHash != later.globalHash) dustMoved = true;
            _ok(A_DUST);
        } catch (bytes memory err) {
            _refused(A_DUST, err, false);
        }
    }

    // ---------------------------------------------------------------- small helpers

    function _maxes(uint256 id) internal view returns (uint256[] memory list) {
        list = new uint256[](poolTokens[id].length);
        for (uint256 k; k < list.length; k++) {
            list[k] = FAR;
        }
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// The pool's tokens picked by the low bits of `mask` (never empty).
    function _subset(uint256 id, uint256 mask) internal view returns (address[] memory out) {
        uint256 count = poolTokens[id].length;
        if (mask == 0) return new address[](0);
        uint256 size;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) != 0) size++;
        }
        if (size == 0) size = 1;
        out = new address[](size);
        uint256 at;
        for (uint256 k; k < count; k++) {
            if (mask & (1 << k) == 0) continue;
            out[at++] = poolTokens[id][k];
        }
        if (at == 0) out[0] = poolTokens[id][0];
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

    /// The actor's balance of the listed tokens, counting a repeated token once.
    function _sum(address[] memory list, address actor) internal view returns (uint256 total) {
        for (uint256 i; i < list.length; i++) {
            if (!_firstOf(list, i)) continue;
            total += _balanceOf(list[i], actor);
        }
    }
}
