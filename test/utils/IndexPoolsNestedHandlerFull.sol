// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { INestedIndexPools } from "./IndexPoolsNestedWorld.sol";
import { NSnap, NestedHolder } from "./IndexPoolsNestedHandlerBase.sol";
import { NestedHandler } from "./IndexPoolsNestedHandler.sol";

/// What a flash join checks: the inner pools' fees per share before, and the deposit.
struct Flash {
    uint256 outer;
    uint256 shares;
    uint256[] fpsBefore;
    uint256[] deposit;
    uint256[] earnedBefore;
}

/// @dev The rest of the actions: share transfers, claim, protocol payment, time, dust, the
/// flash join around an inner fee, and the two negative actions.
contract NestedHandlerFull is NestedHandler {
    using FixedPointMathLib for uint256;

    constructor(
        INestedIndexPools pools_,
        address[] memory toks_,
        address[] memory actors_,
        NestedHolder sink_,
        address flasher_,
        address creator_
    ) NestedHandler(pools_, toks_, actors_, sink_, flasher_, creator_) { }

    // ---------------------------------------------------------------- share transfers

    function transferShares(uint256 seed, uint256 amount, uint256 mode) external {
        (uint256 id, address from, address to, uint256 value) = _plan(seed, amount, mode);
        if (value == 0) {
            if (mode % 6 != 5) return _skip(A_TRANSFER);
        }
        NSnap memory before = _snap();
        _mark(id, from, value);
        if (!_sendShares(id, from, to, value)) return;
        _verify(before, _hashMask(id, true), K_TRANSFER, from, to);
        _ok(A_TRANSFER);
    }

    function transferSharesFrom(uint256 seed, uint256 amount, uint256 mode) external {
        (uint256 id, address from, address to, uint256 value) = _plan(seed, amount, mode);
        address spender = _actor(seed >> 100);
        if (value == 0) {
            if (mode % 6 != 5) return _skip(A_TRANSFER_FROM);
        }
        _approveShares(id, from, spender, value);
        NSnap memory before = _snap();
        _mark(id, from, value);
        vm.prank(spender);
        try ERC20(shareOf[id]).transferFrom(from, to, value) {
            _verify(before, _hashMask(id, true), K_TRANSFER, from, to);
            _ok(A_TRANSFER_FROM);
        } catch (bytes memory err) {
            _refused(A_TRANSFER_FROM, err, false);
        }
    }

    /// A pool (any of the five shares, inner and outer), a sender and receiver among the
    /// actors and the contract holder (self-sends included), and an amount.
    function _plan(uint256 seed, uint256 amount, uint256 mode)
        internal
        view
        returns (uint256 id, address from, address to, uint256 value)
    {
        id = 1 + seed % POOLS;
        from = _sender(seed >> 8);
        to = _sender(seed >> 16);
        uint256 held = _balanceOf(shareOf[id], from);
        uint256 kind = mode % 6;
        if (kind == 0) value = held;
        if (kind == 1) value = held / 2;
        if (kind == 2) value = held / 3;
        if (kind == 3) value = _size(held, amount, 10_000);
        if (kind == 4) value = _size(held, amount, 100);
        if (kind == 5) value = _min(held, 1 + amount % 3);
        if (held == 0) value = 0;
    }

    function _mark(uint256 id, address from, uint256 value) internal {
        moveId = id;
        moveBalance = _balanceOf(shareOf[id], from);
        moveAmount = value;
    }

    function _sendShares(uint256 id, address from, address to, uint256 value)
        internal
        returns (bool ok)
    {
        address share = shareOf[id];
        if (from == address(sink)) {
            bytes memory data = abi.encodeCall(ERC20.transfer, (to, value));
            try sink.exec(share, data) {
                return true;
            } catch (bytes memory err) {
                _refused(A_TRANSFER, err, false);
                return false;
            }
        }
        vm.prank(from);
        try ERC20(share).transfer(to, value) {
            return true;
        } catch (bytes memory err) {
            _refused(A_TRANSFER, err, false);
        }
    }

    function _approveShares(uint256 id, address from, address spender, uint256 value) internal {
        address share = shareOf[id];
        if (from == address(sink)) {
            sink.exec(share, abi.encodeCall(ERC20.approve, (spender, value)));
            return;
        }
        vm.prank(from);
        ERC20(share).approve(spender, value);
    }

    // ---------------------------------------------------------------- claim and protocol

    function claim(uint256 seed, bool toOther) external {
        address actor = _actor(seed);
        address token = uni[(seed >> 8) % UNI];
        address recipient = toOther ? _actor(seed >> 16) : actor;
        uint256 owed = pools.deferred(actor, token);
        uint256 had = _balanceOf(token, recipient);
        NSnap memory before = _snap();
        vm.prank(actor);
        try pools.claim(token, recipient) returns (uint256 paid) {
            deferredGhost[token] -= paid;
            if (paid != owed) claimWrong = true;
            if (_balanceOf(token, recipient) != had + paid) claimWrong = true;
            if (pools.deferred(actor, token) != 0) claimWrong = true;
            _verify(before, _shareMask(token), K_STILL, address(0), address(0));
            _ok(A_CLAIM);
        } catch (bytes memory err) {
            _refused(A_CLAIM, err, false);
        }
    }

    function payProtocol(uint256 seed) external {
        address token = uni[seed % UNI];
        uint256 owed = pools.owed(token);
        uint256 had = _balanceOf(token, pools.protocol());
        NSnap memory before = _snap();
        try pools.payProtocol(token) returns (uint256 paid) {
            owedGhost[token] = 0;
            if (paid != owed) protocolWrong = true;
            if (pools.owed(token) != 0) protocolWrong = true;
            if (_balanceOf(token, pools.protocol()) != had + paid) protocolWrong = true;
            _verify(before, _shareMask(token), K_STILL, address(0), address(0));
            _ok(A_PAY);
        } catch (bytes memory err) {
            _refused(A_PAY, err, false);
        }
    }

    // ---------------------------------------------------------------- time and dust

    function warp(uint256 seed, uint256 span) external {
        uint256 unit = seed % 4 == 0 ? 1 : seed % 4 == 1 ? 60 : seed % 4 == 2 ? 3600 : 86_400;
        NSnap memory before = _snap();
        vm.warp(block.timestamp + 1 + span % (unit * 24));
        _verifyViews(before, 0, 0x3e, K_RISE, address(0), address(0));
        _ok(A_WARP);
    }

    /// Plain tokens sent straight to the contract change nothing it books.
    function dust(uint256 seed, uint256 amount) external {
        address token = toks[seed % toks.length];
        address actor = _actor(seed >> 8);
        amount = 1 + amount % (10 ** (1 + (seed >> 16) % 20));
        NSnap memory before = _snap();
        vm.prank(actor);
        try ERC20(token).transfer(address(pools), amount) {
            dusted[token] += amount;
            NSnap memory later = _verify(before, 0, K_STILL, address(0), address(0));
            if (before.globalHash != later.globalHash) dustMoved = true;
            _ok(A_DUST);
        } catch (bytes memory err) {
            _refused(A_DUST, err, false);
        }
    }

    // ---------------------------------------------------------------- negative actions

    /// A step on an inner pool after a step that moved its share must revert
    /// `InnerAfterShare`, before anything else happens.
    function forbiddenOrder(uint256 seed, uint256 amount) external {
        uint256 outer = 3 + seed % 2;
        uint256 inner = outer == 3 ? 1 + (seed >> 4) % 2 : 1;
        uint256 at = _firstShareOf(outer, inner);
        (uint256 posIn, uint256 posOut) = _randomPair(inner, seed >> 8);
        uint256 variant = (seed >> 12) % 3;
        IndexPools.Step[] memory steps;
        if (variant == 2) {
            steps = new IndexPools.Step[](3);
            steps[0] = _shareStep(3, _firstShareOf(3, 1), true, seed >> 16, amount);
            steps[1] = _shareStep(4, _firstShareOf(4, 1), false, seed >> 20, amount);
            steps[2] = _step(1, posIn, posOut, amount, true);
        } else {
            steps = new IndexPools.Step[](2);
            steps[0] = _shareStep(outer, at, variant == 0, seed >> 16, amount);
            steps[1] = _step(inner, posIn, posOut, amount, true);
        }
        try pools.swap(steps, address(this), FAR) {
            orderBroken = true;
        } catch (bytes memory err) {
            bytes4 selector = err.length < 4 ? bytes4(0) : bytes4(err);
            if (selector != IndexPoolsState.InnerAfterShare.selector) orderBroken = true;
            refusedBy[selector]++;
        }
        reverts[A_NEG_ORDER]++;
        _ok(A_NEG_ORDER);
    }

    /// A share can never be sent to the singleton, by `transfer` or `transferFrom`.
    function shareToSingleton(uint256 seed, bool viaFrom) external {
        uint256 id = 1 + seed % POOLS;
        address actor = _actor(seed >> 8);
        if (_balanceOf(shareOf[id], actor) == 0) return _skip(A_NEG_SINGLETON);
        address share = shareOf[id];
        bytes memory err;
        bool ok;
        if (viaFrom) {
            vm.prank(actor);
            ERC20(share).approve(address(this), 1);
            try ERC20(share).transferFrom(actor, address(pools), 1) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        } else {
            vm.prank(actor);
            try ERC20(share).transfer(address(pools), 1) {
                ok = true;
            } catch (bytes memory e) {
                err = e;
            }
        }
        if (ok) singletonReceived = true;
        if (!ok) {
            bytes4 selector = err.length < 4 ? bytes4(0) : bytes4(err);
            if (selector != IndexShare.InvalidRecipient.selector) singletonReceived = true;
        }
        reverts[A_NEG_SINGLETON]++;
        _ok(A_NEG_SINGLETON);
    }

    // ---------------------------------------------------------------- flash join

    /// A fresh holder joins an outer pool, an inner pool earns a fee (a swap, or a donation
    /// that fully releases after a warp), and it collects and leaves. What it collects beyond
    /// what it had must not exceed what holding the deposited inner shares would have earned.
    function flashJoin(uint256 seed, uint256 amount, bool viaDonation) external {
        Flash memory f;
        f.outer = 3 + seed % 2;
        if (viaDonation) {
            if (!_noPending(f.outer)) viaDonation = false;
        }
        f.shares = pools.totalSupply(f.outer) / 1000 + 1;
        if (!_ensureJoin(flasher, f.outer, f.shares)) return _skip(A_FLASH);
        _captureFlash(f);
        if (!_joinFlash(f)) return;
        uint256 inner = _innerPick(f.outer, seed >> 4);
        if (viaDonation) {
            _donateWarp(inner, seed >> 8, amount);
        } else {
            _swapInner(inner, seed >> 8, amount);
        }
        _settleFlash(f);
        flashRuns++;
        _ok(A_FLASH);
    }

    function _noPending(uint256 outer) internal view returns (bool) {
        for (uint256 k; k < poolTokens[outer].length; k++) {
            if (pools.unreleased(outer, poolTokens[outer][k]) != 0) return false;
        }
        return true;
    }

    function _innerPick(uint256 outer, uint256 seed) internal view returns (uint256) {
        uint256 count;
        for (uint256 k; k < 8; k++) {
            if (innerId[outer][k] != 0) count++;
        }
        uint256 want = seed % count;
        for (uint256 k; k < 8; k++) {
            if (innerId[outer][k] == 0) continue;
            if (want == 0) return innerId[outer][k];
            want--;
        }
        return 0;
    }

    /// Fees per share of every inner pool's tokens, and the flasher's earned figures.
    function _captureFlash(Flash memory f) internal view {
        f.fpsBefore = _innerFps(f.outer);
        f.earnedBefore = pools.earned(f.outer, flasher);
    }

    function _innerFps(uint256 outer) internal view returns (uint256[] memory out) {
        out = new uint256[](16);
        uint256 at;
        for (uint256 k; k < 8; k++) {
            uint256 inner = innerId[outer][k];
            if (inner == 0) continue;
            for (uint256 i; i < poolTokens[inner].length; i++) {
                out[at++] = pools.feesPerShare(inner, poolTokens[inner][i]);
            }
        }
    }

    function _joinFlash(Flash memory f) internal returns (bool) {
        uint256[] memory maxIn = _maxes(f.outer);
        uint256[] memory held = _holdings(flasher, f.outer);
        vm.prank(flasher);
        try pools.join(f.outer, f.shares, maxIn, FAR) {
            uint256[] memory now_ = _holdings(flasher, f.outer);
            f.deposit = new uint256[](held.length);
            for (uint256 k; k < held.length; k++) {
                f.deposit[k] = held[k] - now_[k];
            }
            return true;
        } catch (bytes memory err) {
            _refused(A_FLASH, err, false);
            return false;
        }
    }

    function _swapInner(uint256 inner, uint256 seed, uint256 amount) internal {
        (uint256 posIn, uint256 posOut) = _randomPair(inner, seed);
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = _step(inner, posIn, posOut, amount, true);
        _runSwap(steps, _actor(seed >> 8), 0, A_SWAP);
    }

    function _donateWarp(uint256 inner, uint256 seed, uint256 amount) internal {
        uint256 pos = seed % poolTokens[inner].length;
        if (_donateAs(_actor(seed >> 8), inner, pos, amount)) _ok(A_DONATE);
        vm.warp(block.timestamp + 86_401);
    }

    function _settleFlash(Flash memory f) internal {
        address[] memory list = feeToks[f.outer];
        uint256[] memory had = _balancesOf(list, flasher);
        vm.prank(flasher);
        try pools.collect(f.outer, list) returns (uint256[] memory paid) {
            uint256[] memory bound = _flashBound(f);
            for (uint256 i; i < list.length; i++) {
                collected[f.outer][list[i]] += paid[i];
                if (_balanceOf(list[i], flasher) != had[i] + paid[i]) collectWrong = true;
                if (paid[i] < f.earnedBefore[i]) flashProfit = true;
                if (paid[i] > f.earnedBefore[i] + bound[i] + 1) flashProfit = true;
            }
        } catch (bytes memory err) {
            _refused(A_FLASH, err, false);
        }
        _exitFlasher(f.outer);
    }

    /// For each fee token: the deposited shares of each inner pool times its fee per share
    /// rise since before the join.
    function _flashBound(Flash memory f) internal view returns (uint256[] memory bound) {
        bound = new uint256[](feeToks[f.outer].length);
        uint256[] memory fpsNow = _innerFps(f.outer);
        uint256 at;
        for (uint256 k; k < 8; k++) {
            uint256 inner = innerId[f.outer][k];
            if (inner == 0) continue;
            for (uint256 i; i < poolTokens[inner].length; i++) {
                uint256 rise = fpsNow[at] - f.fpsBefore[at];
                at++;
                uint256 fee = _feePos(f.outer, poolTokens[inner][i]);
                bound[fee] += f.deposit[k].fullMulDiv(rise, 1 << 128);
            }
        }
    }

    function _exitFlasher(uint256 outer) internal {
        uint256 shares = _balanceOf(shareOf[outer], flasher);
        uint256[] memory minOut = new uint256[](poolTokens[outer].length);
        vm.prank(flasher);
        try pools.exit(outer, shares, minOut, new address[](0), FAR) { }
        catch (bytes memory err) {
            _refused(A_FLASH, err, false);
        }
    }
}
