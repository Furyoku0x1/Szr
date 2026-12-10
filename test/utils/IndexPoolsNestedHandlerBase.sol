// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexMath } from "../../src/index/IndexMath.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { INestedIndexPools } from "./IndexPoolsNestedWorld.sol";

/// @notice A contract holder that never collects by itself: it only moves what it is told to.
contract NestedHolder {
    function exec(address target, bytes calldata data) external returns (bytes memory out) {
        bool ok;
        (ok, out) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(out, 0x20), mload(out))
            }
        }
    }
}

/// Everything the handler compares around one action.
struct NSnap {
    bytes32[6] poolHash;
    bytes32 globalHash;
    uint256[] earned;
}

/// @dev State, ghosts, flags and snapshot helpers of the nested invariant handler. World:
/// pool ids B1=1 {T0,T1,T2}, B2=2 {T1,T2,T3}, A1=3 {S_B1,S_B2,T4}, A2=4 {S_B1,T0}, P=5 {T0,T4}.
/// Holders: four actors, a never-collecting contract, a flasher, DEAD, the creator, the protocol.
abstract contract NestedHandlerBase is Test {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant POOLS = 5;
    uint256 internal constant HOLD = 9;
    uint256 internal constant ACTOR_COUNT = 4;
    uint256 internal constant SENDERS = 5;
    uint256 internal constant SLOTS = 7;
    uint256 internal constant UNI = 7;
    uint256 internal constant POOL_WORDS = 57;
    uint256 internal constant POOLS_SLOT = 6;
    uint256 internal constant HOLDER_FEES_SLOT = 8;
    uint256 internal constant SETTLED_SLOT = 11;
    int256 internal constant LN_TOLERANCE = 40;

    uint256 internal constant A_JOIN = 0;
    uint256 internal constant A_EXIT = 1;
    uint256 internal constant A_EXIT_DEFER = 2;
    uint256 internal constant A_SWAP = 3;
    uint256 internal constant A_SPLIT = 4;
    uint256 internal constant A_CHAIN = 5;
    uint256 internal constant A_CYCLE = 6;
    uint256 internal constant A_MIXED = 7;
    uint256 internal constant A_DONATE = 8;
    uint256 internal constant A_COLLECT = 9;
    uint256 internal constant A_TRANSFER = 10;
    uint256 internal constant A_TRANSFER_FROM = 11;
    uint256 internal constant A_CLAIM = 12;
    uint256 internal constant A_PAY = 13;
    uint256 internal constant A_WARP = 14;
    uint256 internal constant A_DUST = 15;
    uint256 internal constant A_FLASH = 16;
    uint256 internal constant A_NEG_ORDER = 17;
    uint256 internal constant A_NEG_SINGLETON = 18;
    uint256 internal constant ACTIONS = 19;

    /// Earned figures never change / may only rise / change for a transfer / for a collect.
    uint256 internal constant K_STILL = 0;
    uint256 internal constant K_RISE = 1;
    uint256 internal constant K_TRANSFER = 2;
    uint256 internal constant K_COLLECT = 3;

    INestedIndexPools internal pools;
    NestedHolder internal sink;
    address internal flasher;
    address[] internal toks;
    address[] internal actors;
    address[] internal holders;
    address[] internal uni;
    uint256 internal moveId;
    uint256 internal moveBalance;
    uint256 internal moveAmount;

    mapping(uint256 id => address[]) internal poolTokens;
    mapping(uint256 id => address[]) internal feeToks;
    mapping(uint256 id => uint256[]) internal poolScale;
    mapping(uint256 id => uint256[]) internal poolWeights;
    mapping(uint256 id => uint256) internal poolFee;
    mapping(uint256 id => address) internal shareOf;
    mapping(address share => uint256) internal shareId;
    mapping(uint256 id => uint256[8]) internal innerId;
    mapping(uint256 id => uint256) internal outerMask;
    mapping(address token => uint256[]) internal poolsOf;

    // Ghosts: fees credited to a pool's holders by swaps (net of the protocol's cut) and by
    // donations (net of the cut, counted when given), and what `collect` paid out.
    mapping(uint256 id => mapping(address token => uint256)) public swapCredit;
    mapping(uint256 id => mapping(address token => uint256)) public donated;
    mapping(uint256 id => mapping(address token => uint256)) public collected;
    mapping(address token => uint256) public owedGhost;
    mapping(address token => uint256) public deferredGhost;
    mapping(address token => uint256) public dusted;
    mapping(uint256 id => uint256) internal supplyFloor;

    bool public isolationBroken;
    bool public earnedWrong;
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
    bool public orderBroken;
    bool public singletonReceived;
    bool public flashProfit;
    uint256 public unexpectedReverts;
    bytes4 public lastUnexpected;
    uint256 public totalCalls;
    uint256[19] public calls;
    uint256[19] public reverts;
    uint256[19] public skips;
    mapping(bytes4 selector => uint256) public refusedBy;
    // Volume counters.
    uint256 public shareSwaps;
    uint256 public mixedBeforeShare;
    uint256 public chainedViaShare;
    uint256 public passCollects;
    uint256 public closedCycles;
    uint256 public holdersJoinedInner;
    uint256 public flashRuns;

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

    function _tolerated(bytes4 selector) internal pure returns (bool) {
        if (selector == IndexPoolsState.OutflowLimit.selector) return true;
        if (selector == IndexPoolsState.BalanceTooLow.selector) return true;
        if (selector == IndexPoolsState.TradeTooSmall.selector) return true;
        if (selector == IndexMath.MaxOutRatio.selector) return true;
        return selector == IndexMath.MaxInRatio.selector;
    }

    // ---------------------------------------------------------------- lookups

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % ACTOR_COUNT];
    }

    /// Any holder that can send shares: the four actors and the contract holder.
    function _sender(uint256 seed) internal view returns (address) {
        return holders[seed % SENDERS];
    }

    function _holderIndex(address who) internal view returns (uint256) {
        for (uint256 index; index < HOLD; index++) {
            if (holders[index] == who) return index;
        }
        revert("unknown holder");
    }

    function _uniIndex(address token) internal view returns (uint256) {
        for (uint256 index; index < UNI; index++) {
            if (uni[index] == token) return index;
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

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return ERC20(token).balanceOf(who);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _size(uint256 base, uint256 seed, uint256 maxBps) internal pure returns (uint256) {
        uint256 size = base * (1 + seed % maxBps) / 10_000;
        size >>= (seed >> 32) % 12;
        return size == 0 ? 1 : size;
    }

    /// Mask of the pools whose raw state an action on `id` may touch: `id` and, when
    /// `withInner`, the inner pools whose shares `id` holds.
    function _hashMask(uint256 id, bool withInner) internal view returns (uint256 mask) {
        mask = 1 << id;
        if (!withInner) return mask;
        for (uint256 k; k < 8; k++) {
            if (innerId[id][k] != 0) mask |= 1 << innerId[id][k];
        }
    }

    /// The mask of the one pool behind `token` when it is a share, else zero.
    function _shareMask(address token) internal view returns (uint256) {
        uint256 id = shareId[token];
        return id == 0 ? 0 : 1 << id;
    }

    /// Pools whose earned figures may move with an action on the pools in `mask`: those and
    /// every outer pool that holds one of their shares (pass-through pending in its views).
    function _viewMask(uint256 mask) internal view returns (uint256 out) {
        out = mask;
        for (uint256 id = 1; id <= POOLS; id++) {
            if (mask & (1 << id) != 0) out |= outerMask[id];
        }
    }

    // ---------------------------------------------------------------- snapshots

    function _snap() internal view returns (NSnap memory s) {
        for (uint256 id = 1; id <= POOLS; id++) {
            s.poolHash[id] = _poolHash(id);
        }
        s.globalHash = _globalHash();
        s.earned = _earnedAll();
    }

    /// A pool's whole storage struct, every holder's fee records for it and the checkpoints
    /// of the outer pools in it, read raw so levels and settlement points count too.
    function _poolHash(uint256 id) internal view returns (bytes32 acc) {
        uint256 base = uint256(keccak256(abi.encode(id, POOLS_SLOT)));
        for (uint256 index; index < POOL_WORDS; index++) {
            acc = keccak256(abi.encode(acc, vm.load(address(pools), bytes32(base + index))));
        }
        bytes32 outer = keccak256(abi.encode(id, HOLDER_FEES_SLOT));
        uint256 words = feeToks[id].length * 2;
        for (uint256 h; h < HOLD; h++) {
            uint256 start = uint256(keccak256(abi.encode(holders[h], outer)));
            for (uint256 index; index < words; index++) {
                bytes32 word = vm.load(address(pools), bytes32(start + index));
                acc = keccak256(abi.encode(acc, word));
            }
        }
        acc = _checkpointHash(id, acc);
    }

    function _checkpointHash(uint256 id, bytes32 acc) internal view returns (bytes32) {
        uint256 mask = outerMask[id];
        bytes32 inner = keccak256(abi.encode(id, SETTLED_SLOT));
        for (uint256 outerId = 1; outerId <= POOLS; outerId++) {
            if (mask & (1 << outerId) == 0) continue;
            uint256 start = uint256(keccak256(abi.encode(outerId, inner)));
            for (uint256 index; index < 8; index++) {
                acc =
                    keccak256(abi.encode(acc, vm.load(address(pools), bytes32(start + index))));
            }
        }
        return acc;
    }

    function _globalHash() internal view returns (bytes32 acc) {
        for (uint256 t; t < UNI; t++) {
            acc = keccak256(abi.encode(acc, pools.owed(uni[t])));
            for (uint256 h; h < HOLD; h++) {
                acc = keccak256(abi.encode(acc, pools.deferred(holders[h], uni[t])));
            }
        }
    }

    function _at(uint256 id, uint256 holder, uint256 slot) internal pure returns (uint256) {
        return ((id - 1) * HOLD + holder) * SLOTS + slot;
    }

    function _earnedAll() internal view returns (uint256[] memory out) {
        out = new uint256[](POOLS * HOLD * SLOTS);
        for (uint256 id = 1; id <= POOLS; id++) {
            for (uint256 h; h < HOLD; h++) {
                uint256[] memory list = pools.earned(id, holders[h]);
                for (uint256 k; k < list.length; k++) {
                    out[_at(id, h, k)] = list[k];
                }
            }
        }
    }

    // ---------------------------------------------------------------- comparisons

    /// Runs every check that holds for any action. `mask` lists the pools whose raw state
    /// the action may change; pools outside `_viewMask(mask)` must keep every earned figure.
    function _verify(NSnap memory s, uint256 mask, uint256 kind, address from, address to)
        internal
        returns (NSnap memory)
    {
        return _verifyViews(s, mask, _viewMask(mask), kind, from, to);
    }

    function _verifyViews(
        NSnap memory s,
        uint256 mask,
        uint256 views,
        uint256 kind,
        address from,
        address to
    ) internal returns (NSnap memory n) {
        n = _snap();
        for (uint256 id = 1; id <= POOLS; id++) {
            if (mask & (1 << id) == 0) {
                if (s.poolHash[id] != n.poolHash[id]) isolationBroken = true;
            }
            if (views & (1 << id) == 0) _sameEarned(s, n, id);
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

    function _sameEarned(NSnap memory s, NSnap memory n, uint256 id) internal {
        for (uint256 h; h < HOLD; h++) {
            for (uint256 k; k < SLOTS; k++) {
                if (s.earned[_at(id, h, k)] != n.earned[_at(id, h, k)]) isolationBroken = true;
            }
        }
    }

    function _allEqual(NSnap memory s, NSnap memory n) internal {
        for (uint256 i; i < s.earned.length; i++) {
            if (s.earned[i] != n.earned[i]) earnedWrong = true;
        }
    }

    function _allRise(NSnap memory s, NSnap memory n) internal {
        for (uint256 i; i < s.earned.length; i++) {
            if (n.earned[i] < s.earned[i]) earnedWrong = true;
        }
    }

    /// The sender's and receiver's sum is unchanged to the wei, the sender's figure never
    /// rises, the receiver's never falls, and nobody else's moves.
    function _transferRules(NSnap memory s, NSnap memory n, address from, address to) internal {
        uint256 a = _holderIndex(from);
        uint256 b = _holderIndex(to);
        if (a == b) {
            moveBalance = 0;
            return _allEqual(s, n);
        }
        for (uint256 i; i < s.earned.length; i++) {
            uint256 holder = (i / SLOTS) % HOLD;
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

    function _exactMove(NSnap memory s, NSnap memory n, uint256 a) internal {
        if (moveBalance == 0) return;
        for (uint256 k; k < SLOTS; k++) {
            uint256 had = s.earned[_at(moveId, a, k)];
            uint256 moved = FixedPointMathLib.fullMulDiv(had, moveAmount, moveBalance);
            if (n.earned[_at(moveId, a, k)] != had - moved) earnedWrong = true;
        }
        moveBalance = 0;
    }

    function _collectRules(NSnap memory s, NSnap memory n, address who) internal {
        uint256 a = _holderIndex(who);
        for (uint256 i; i < s.earned.length; i++) {
            uint256 holder = (i / SLOTS) % HOLD;
            if (holder == a) {
                if (n.earned[i] > s.earned[i]) earnedWrong = true;
            } else if (n.earned[i] != s.earned[i]) {
                earnedWrong = true;
            }
        }
    }
}
