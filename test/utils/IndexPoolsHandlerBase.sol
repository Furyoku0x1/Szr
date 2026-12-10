// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexMath } from "../../src/index/IndexMath.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IIndexPools } from "./IndexPoolsWorld.sol";

/// @notice A contract holder of shares that never collects: it can only pass shares on.
contract IndexPoolsSink {
    function send(address share, address to, uint256 amount) external {
        ERC20(share).transfer(to, amount);
    }

    function approveTo(address share, address spender, uint256 amount) external {
        ERC20(share).approve(spender, amount);
    }
}

/// Everything the handler compares around one action.
struct Snap {
    bytes32[5] poolHash;
    bytes32 globalHash;
    uint256[] earned;
    int256[5] value;
    int256[5] perShare;
}

/// @dev State, ghosts, flags and the snapshot and comparison helpers of the handler. Pool ids
/// are 1 to 4; tokens are `toks[0..4]`; holders are four actors, the sink and DEAD.
abstract contract IndexPoolsHandlerBase is Test {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant POOLS = 4;
    uint256 internal constant HOLDERS = 6;
    uint256 internal constant SLOTS = 4;
    uint256 internal constant POOL_WORDS = 49;
    uint256 internal constant FEE_WORDS = 16;
    uint256 internal constant POOLS_SLOT = 6;
    uint256 internal constant HOLDER_FEES_SLOT = 8;
    int256 internal constant LN_TOLERANCE = 40;

    uint256 internal constant A_JOIN = 0;
    uint256 internal constant A_EXIT = 1;
    uint256 internal constant A_EXIT_DEFER = 2;
    uint256 internal constant A_SWAP = 3;
    uint256 internal constant A_SPLIT = 4;
    uint256 internal constant A_CHAIN = 5;
    uint256 internal constant A_CYCLE = 6;
    uint256 internal constant A_DONATE = 7;
    uint256 internal constant A_COLLECT = 8;
    uint256 internal constant A_TRANSFER = 9;
    uint256 internal constant A_TRANSFER_FROM = 10;
    uint256 internal constant A_CLAIM = 11;
    uint256 internal constant A_PAY = 12;
    uint256 internal constant A_WARP = 13;
    uint256 internal constant A_DUST = 14;
    uint256 internal constant ACTIONS = 15;

    /// Earned figures never change / may only rise / change for a transfer / for a collect.
    uint256 internal constant K_STILL = 0;
    uint256 internal constant K_RISE = 1;
    uint256 internal constant K_TRANSFER = 2;
    uint256 internal constant K_COLLECT = 3;

    IIndexPools internal pools;
    IndexPoolsSink internal sink;
    /// The transfer being checked: its pool, the sender's balance before and the amount.
    uint256 internal moveId;
    uint256 internal moveBalance;
    uint256 internal moveAmount;
    address[] internal toks;
    address[] internal actors;
    address[] internal holders;
    mapping(uint256 id => address[]) internal poolTokens;
    mapping(uint256 id => uint256[]) internal poolWeights;
    mapping(uint256 id => uint256[]) internal poolScale;
    mapping(uint256 id => uint256) internal poolFee;
    mapping(address token => uint256[]) internal poolsOf;

    // Ghosts: fees credited to holders by swaps, donations added to the holders (less the
    // protocol's cut), and what `collect` paid out.
    mapping(uint256 id => mapping(address token => uint256)) public swapCredit;
    mapping(uint256 id => mapping(address token => uint256)) public donated;
    mapping(uint256 id => mapping(address token => uint256)) public collected;
    // Ghosts for the contract-wide figures: the protocol's cut, deferred exits (all holders
    // together) and tokens sent straight to the contract.
    mapping(address token => uint256) public owedGhost;
    mapping(address token => uint256) public deferredGhost;
    mapping(address token => uint256) public dusted;
    mapping(uint256 id => uint256) internal supplyFloor;
    uint256 public closedCycles;

    bool public isolationBroken;
    bool public earnedWrong;
    bool public valueFell;
    bool public perShareFell;
    bool public netMismatch;
    bool public bookMismatch;
    bool public feeOff;
    bool public owedWrong;
    bool public collectWrong;
    bool public claimWrong;
    bool public protocolWrong;
    bool public dustMoved;
    bool public lockStuck;
    bool public joinExitWrong;
    uint256 public unexpectedReverts;
    bytes4 public lastUnexpected;
    uint256 public totalCalls;
    uint256[15] public calls;
    uint256[15] public reverts;
    uint256[15] public skips;
    mapping(bytes4 selector => uint256) public refusedBy;

    function holderCount() external view returns (uint256) {
        return holders.length;
    }

    function holderAt(uint256 index) external view returns (address) {
        return holders[index];
    }

    // ---------------------------------------------------------------- bookkeeping

    function _ok(uint256 action) internal {
        calls[action]++;
        totalCalls++;
    }

    function _skip(uint256 action) internal {
        skips[action]++;
    }

    function _refused(uint256 action, bytes memory err, bool tolerant) internal {
        calls[action]++;
        reverts[action]++;
        totalCalls++;
        bytes4 selector = err.length < 4 ? bytes4(0) : bytes4(err);
        refusedBy[selector]++;
        if (tolerant) {
            if (_tolerated(selector)) return;
        }
        unexpectedReverts++;
        lastUnexpected = selector;
    }

    /// The refusals a swap may legitimately give for the random amounts the handler picks.
    function _tolerated(bytes4 selector) internal pure returns (bool) {
        if (selector == IndexPoolsState.OutflowLimit.selector) return true;
        if (selector == IndexPoolsState.BalanceTooLow.selector) return true;
        if (selector == IndexPoolsState.TradeTooSmall.selector) return true;
        if (selector == IndexMath.MaxOutRatio.selector) return true;
        return selector == IndexMath.MaxInRatio.selector;
    }

    // ---------------------------------------------------------------- lookups

    function _id(uint256 seed) internal pure returns (uint256) {
        return 1 + seed % POOLS;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    /// Any holder that can send shares: the four actors and the sink.
    function _sender(uint256 seed) internal view returns (address) {
        return holders[seed % (HOLDERS - 1)];
    }

    function _holderIndex(address who) internal view returns (uint256) {
        for (uint256 index; index < HOLDERS; index++) {
            if (holders[index] == who) return index;
        }
        revert("unknown holder");
    }

    function _tokIndex(address token) internal view returns (uint256) {
        for (uint256 index; index < toks.length; index++) {
            if (toks[index] == token) return index;
        }
        revert("unknown token");
    }

    function _pos(uint256 id, address token) internal view returns (uint256) {
        address[] storage list = poolTokens[id];
        for (uint256 index; index < list.length; index++) {
            if (list[index] == token) return index;
        }
        return type(uint256).max;
    }

    function _share(uint256 id) internal view returns (ERC20) {
        return ERC20(pools.pool(id).share);
    }

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return ERC20(token).balanceOf(who);
    }

    /// A random size from a share of `base` of up to `maxBps`, also shrunk by a random
    /// power of two, never zero.
    function _size(uint256 base, uint256 seed, uint256 maxBps) internal pure returns (uint256) {
        uint256 size = base * (1 + seed % maxBps) / 10_000;
        size >>= (seed >> 32) % 12;
        return size == 0 ? 1 : size;
    }

    // ---------------------------------------------------------------- snapshots

    function _snap() internal view returns (Snap memory s) {
        for (uint256 id = 1; id <= POOLS; id++) {
            s.poolHash[id] = _poolHash(id);
            s.value[id] = _value(id);
            s.perShare[id] =
                s.value[id] - FixedPointMathLib.lnWad(int256(pools.totalSupply(id)));
        }
        s.globalHash = _globalHash();
        s.earned = _earnedAll();
    }

    /// A pool's whole storage struct and every holder's fee records for it, read raw so the
    /// outflow levels and settlement points count too.
    function _poolHash(uint256 id) internal view returns (bytes32 acc) {
        uint256 base = uint256(keccak256(abi.encode(id, POOLS_SLOT)));
        for (uint256 index; index < POOL_WORDS; index++) {
            acc = keccak256(abi.encode(acc, vm.load(address(pools), bytes32(base + index))));
        }
        bytes32 outer = keccak256(abi.encode(id, HOLDER_FEES_SLOT));
        for (uint256 h; h < HOLDERS; h++) {
            uint256 start = uint256(keccak256(abi.encode(holders[h], outer)));
            for (uint256 index; index < FEE_WORDS; index++) {
                bytes32 word = vm.load(address(pools), bytes32(start + index));
                acc = keccak256(abi.encode(acc, word));
            }
        }
    }

    function _globalHash() internal view returns (bytes32 acc) {
        for (uint256 t; t < toks.length; t++) {
            acc = keccak256(abi.encode(acc, pools.owed(toks[t])));
            for (uint256 h; h < HOLDERS; h++) {
                acc = keccak256(abi.encode(acc, pools.deferred(holders[h], toks[t])));
            }
        }
    }

    function _value(uint256 id) internal view returns (int256 total) {
        uint256[] memory bal = pools.balances(id);
        for (uint256 k; k < bal.length; k++) {
            int256 ln = FixedPointMathLib.lnWad(int256(bal[k] * poolScale[id][k]));
            total += ln * int256(poolWeights[id][k]) / 1e18;
        }
    }

    function _at(uint256 id, uint256 holder, uint256 slot) internal pure returns (uint256) {
        return ((id - 1) * HOLDERS + holder) * SLOTS + slot;
    }

    function _earnedAll() internal view returns (uint256[] memory out) {
        out = new uint256[](POOLS * HOLDERS * SLOTS);
        for (uint256 id = 1; id <= POOLS; id++) {
            for (uint256 h; h < HOLDERS; h++) {
                uint256[] memory list = pools.earned(id, holders[h]);
                for (uint256 k; k < list.length; k++) {
                    out[_at(id, h, k)] = list[k];
                }
            }
        }
    }

    // ---------------------------------------------------------------- comparisons

    /// Runs every check that holds for any action: isolation, earned rules, the lock.
    function _verify(Snap memory s, uint256 mask, uint256 kind, address from, address to)
        internal
        returns (Snap memory n)
    {
        n = _snap();
        for (uint256 id = 1; id <= POOLS; id++) {
            if (mask & (1 << id) != 0) continue;
            if (s.poolHash[id] != n.poolHash[id]) isolationBroken = true;
            _sameEarned(s, n, id);
        }
        if (kind == K_STILL) _allEqual(s, n);
        if (kind == K_RISE) _allRise(s, n);
        if (kind == K_TRANSFER) _transferRules(s, n, from, to);
        if (kind == K_COLLECT) _collectRules(s, n, from);
        _lockCheck();
    }

    function _lockCheck() internal {
        try pools.totalSupply(1) returns (uint256) { }
        catch {
            lockStuck = true;
        }
    }

    function _sameEarned(Snap memory s, Snap memory n, uint256 id) internal {
        for (uint256 h; h < HOLDERS; h++) {
            for (uint256 k; k < SLOTS; k++) {
                if (s.earned[_at(id, h, k)] != n.earned[_at(id, h, k)]) isolationBroken = true;
            }
        }
    }

    function _allEqual(Snap memory s, Snap memory n) internal {
        for (uint256 i; i < s.earned.length; i++) {
            if (s.earned[i] != n.earned[i]) earnedWrong = true;
        }
    }

    function _allRise(Snap memory s, Snap memory n) internal {
        for (uint256 i; i < s.earned.length; i++) {
            if (n.earned[i] < s.earned[i]) earnedWrong = true;
        }
    }

    /// Invariant 9: the sender's and receiver's sum is unchanged to the wei, the sender's
    /// figure never rises, the receiver's never falls, and nobody else's moves.
    function _transferRules(Snap memory s, Snap memory n, address from, address to) internal {
        uint256 a = _holderIndex(from);
        uint256 b = _holderIndex(to);
        if (a == b) {
            moveBalance = 0;
            return _allEqual(s, n);
        }
        for (uint256 i; i < s.earned.length; i++) {
            uint256 holder = (i / SLOTS) % HOLDERS;
            if (holder == a) {
                if (n.earned[i] > s.earned[i]) earnedWrong = true;
            } else if (holder == b) {
                if (n.earned[i] < s.earned[i]) earnedWrong = true;
            } else if (n.earned[i] != s.earned[i]) {
                earnedWrong = true;
            }
        }
        for (uint256 id = 1; id <= POOLS; id++) {
            for (uint256 k; k < SLOTS; k++) {
                uint256 before = s.earned[_at(id, a, k)] + s.earned[_at(id, b, k)];
                uint256 later = n.earned[_at(id, a, k)] + n.earned[_at(id, b, k)];
                if (before != later) earnedWrong = true;
            }
        }
        _exactMove(s, n, a);
    }

    /// The sender gives up exactly `earned * amount / balance` rounded down, no more.
    function _exactMove(Snap memory s, Snap memory n, uint256 a) internal {
        if (moveBalance == 0) return;
        for (uint256 k; k < SLOTS; k++) {
            uint256 had = s.earned[_at(moveId, a, k)];
            uint256 moved = FixedPointMathLib.fullMulDiv(had, moveAmount, moveBalance);
            if (n.earned[_at(moveId, a, k)] != had - moved) earnedWrong = true;
        }
        moveBalance = 0;
    }

    /// A collect only lowers the caller's figures and leaves every other holder's alone.
    function _collectRules(Snap memory s, Snap memory n, address who) internal {
        uint256 a = _holderIndex(who);
        for (uint256 i; i < s.earned.length; i++) {
            uint256 holder = (i / SLOTS) % HOLDERS;
            if (holder == a) {
                if (n.earned[i] > s.earned[i]) earnedWrong = true;
            } else if (n.earned[i] != s.earned[i]) {
                earnedWrong = true;
            }
        }
    }

    /// Invariant 4 on the pools in `mask`: the value function `product of stored^weight`.
    function _checkValue(Snap memory s, Snap memory n, uint256 mask) internal {
        for (uint256 id = 1; id <= POOLS; id++) {
            if (mask & (1 << id) == 0) continue;
            if (n.value[id] + LN_TOLERANCE < s.value[id]) valueFell = true;
        }
    }

    function _checkPerShare(Snap memory s, Snap memory n, uint256 id) internal {
        if (n.perShare[id] + LN_TOLERANCE < s.perShare[id]) perShareFell = true;
    }
}
