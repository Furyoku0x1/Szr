// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { IIndexHookCalls } from "../../src/interfaces/IIndexHook.sol";
import { IIndexPoolsHook } from "../../src/interfaces/IIndexPoolsHook.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IIndexPools } from "../utils/IndexPoolsWorld.sol";
import { IndexPoolsNestedWorld } from "../utils/IndexPoolsNestedWorld.sol";

/// A hook that makes the calls it was armed with from inside `beforeSwap` and `afterSwap`,
/// folding every result into storage so the differential compares them. It answers
/// `indexHookCalls()` with a fixed value, so it can be one-sided. Nothing here depends on gas.
contract ThirdHook is IIndexPoolsHook, IIndexHookCalls {
    error NestedFailed(bytes ret);

    address public immutable pools;
    uint256 internal immutable _answer;
    bytes[] internal _beforeActs;
    bytes[] internal _afterActs;
    bool public strict;
    /// Run the armed acts at the first hook call only (a swap calls a hook once per step).
    bool public once;
    bool public spent;
    bool public lastOk;
    bytes32 public digest;
    uint256 public okCount;
    uint256 public failCount;

    constructor(address pools_, uint256 answer_) {
        pools = pools_;
        _answer = answer_;
    }

    function indexHookCalls() external view returns (uint256) {
        return _answer;
    }

    /// `strict` makes a failed act revert the hook call, and so the whole swap.
    function arm(bytes[] calldata before_, bytes[] calldata after_, bool strict_) external {
        delete _beforeActs;
        delete _afterActs;
        for (uint256 i; i < before_.length; i++) {
            _beforeActs.push(before_[i]);
        }
        for (uint256 i; i < after_.length; i++) {
            _afterActs.push(after_[i]);
        }
        strict = strict_;
        once = false;
        spent = false;
    }

    function setOnce() external {
        once = true;
    }

    /// A call from this hook outside any hook call: its own pools then skip it.
    function exec(bytes calldata data) external returns (bytes memory ret) {
        bool ok;
        (ok, ret) = pools.call(data);
        if (!ok) revert NestedFailed(ret);
    }

    function beforeSwap(uint256, address, address, address) external {
        _run(_beforeActs);
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        _run(_afterActs);
    }

    function _run(bytes[] storage acts) internal {
        uint256 n = acts.length;
        if (once) {
            if (spent) return;
            spent = true;
        }
        for (uint256 i; i < n; i++) {
            (bool ok, bytes memory ret) = pools.call(acts[i]);
            digest = keccak256(abi.encode(digest, ok, ret));
            lastOk = ok;
            if (ok) okCount++;
            else failCount++;
            if (!ok) {
                if (strict) revert NestedFailed(ret);
            }
        }
    }
}

/// Third pass on the three gas changes (A, B, C), with hooked pools. As in
/// `AuditCoreSecond`, every action runs on the working tree, again on the e2c7333 runtime
/// etched in place (`test/audit/head/*`), and once more on the working tree; success, return
/// or revert data, logs and the final value of every written slot must match. Hooks run
/// before all steps and after all steps, never between them, so the new coverage is a hook's
/// own trade writing this window's level first: the user's first step then takes the lazy
/// outflow path (`_checkStoredOutflow`), and so do the hook's after-swap trades.
contract AuditCoreThirdTest is IndexPoolsNestedWorld {
    struct Run {
        bool ok;
        bytes ret;
        bytes32 logs;
        address[] accounts;
        bytes32[] slots;
    }

    uint256 internal constant CHAIN_AMOUNT = type(uint256).max;
    uint256 internal constant ALL_POOLS = 0x7e;

    bytes internal headCode;
    bytes32 internal newHash;
    address[] internal toks;
    address[] internal actors;
    ThirdHook[4] internal hooks;
    /// Hook index plus one for each pool id 1 to 6; zero for none.
    uint256[7] internal hookOf;
    uint256 internal calls;
    uint256 internal passed;
    uint256 internal nestedOk;
    uint256 internal nestedAll;
    uint256 internal lazySteps;

    function setUp() public override {
        super.setUp();
        vm.warp(1_800_000_000);
        address headAux = deployCode(
            "HeadPoolsAux.sol:HeadPoolsAux",
            abi.encode(ISzrLiquidity(address(liquidity)), protocol)
        );
        address head = deployCode(
            "HeadPools.sol:HeadPools",
            abi.encode(
                ISzrLiquidity(address(liquidity)),
                protocol,
                headAux,
                address(0),
                new address[](0)
            )
        );
        headCode = head.code;
        newHash = address(pools).codehash;
        assertTrue(keccak256(headCode) != newHash, "head differs");
        actors.push(address(this));
        actors.push(alice);
        actors.push(bob);
    }

    // ------------------------------------------------------------- differential core

    function _exec(address who, address target, bytes memory data)
        internal
        returns (Run memory run)
    {
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(who);
        (run.ok, run.ret) = target.call(data);
        Vm.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        run.logs = keccak256(abi.encode(vm.getRecordedLogs()));
        uint256 count;
        for (uint256 i; i < acc.length; i++) {
            count += acc[i].storageAccesses.length;
        }
        run.accounts = new address[](count);
        run.slots = new bytes32[](count);
        uint256 n;
        for (uint256 i; i < acc.length; i++) {
            Vm.StorageAccess[] memory s = acc[i].storageAccesses;
            for (uint256 k; k < s.length; k++) {
                if (!s[k].isWrite) continue;
                run.accounts[n] = s[k].account;
                run.slots[n] = s[k].slot;
                n++;
            }
        }
        assembly ("memory-safe") {
            mstore(mload(add(run, 0x60)), n)
            mstore(mload(add(run, 0x80)), n)
        }
    }

    function _state(Run memory a, Run memory b) internal view returns (bytes32[] memory out) {
        out = new bytes32[](a.slots.length + b.slots.length);
        for (uint256 i; i < a.slots.length; i++) {
            out[i] = vm.load(a.accounts[i], a.slots[i]);
        }
        for (uint256 i; i < b.slots.length; i++) {
            out[a.slots.length + i] = vm.load(b.accounts[i], b.slots[i]);
        }
    }

    function _diff(address who, address target, bytes memory data)
        internal
        returns (bool ok, bytes memory ret)
    {
        uint256 snap = vm.snapshotState();
        Run memory first = _exec(who, target, data);
        vm.revertToState(snap);
        vm.etch(address(pools), headCode);
        Run memory old = _exec(who, target, data);
        bytes32[] memory oldState = _state(first, old);
        vm.revertToState(snap);
        vm.deleteStateSnapshot(snap);
        assertEq(address(pools).codehash, newHash, "code restored");
        Run memory last = _exec(who, target, data);
        assertEq(first.ok, last.ok, "replay ok");
        assertEq(old.ok, last.ok, "ok differs");
        assertEq(old.ret, last.ret, "return or revert data differs");
        assertEq(old.logs, last.logs, "logs differ");
        bytes32[] memory newState = _state(first, old);
        for (uint256 i; i < newState.length; i++) {
            assertEq(oldState[i], newState[i], "final storage differs");
        }
        calls++;
        if (last.ok) passed++;
        return (last.ok, last.ret);
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        assembly ("memory-safe") {
            sel := mload(add(ret, 0x20))
        }
    }

    /// The selector of the error a strict hook wrapped in `NestedFailed`.
    function _innerSelector(bytes memory ret) internal pure returns (bytes4) {
        assertEq(_selector(ret), ThirdHook.NestedFailed.selector, "wrapped");
        bytes memory body = new bytes(ret.length - 4);
        for (uint256 i; i < body.length; i++) {
            body[i] = ret[i + 4];
        }
        return _selector(abi.decode(body, (bytes)));
    }

    // ------------------------------------------------------------- world

    /// Tokens a, b, c. Pools: 1 [a,b,c] on hook 0 (both calls), 2 [a,b] on hook 1 (before
    /// only), 3 [b,c] on hook 2 (after only), 4 [a,c] with no hook, 5 [a,b] on hook 0 at 1%,
    /// 6 [b,c] on hook 3 (both calls; a pool the other hooks may not trade from inside).
    function _world() internal {
        toks = _tokens(_same(18, 3));
        uint256[4] memory answers = [uint256(0), 1, 2, 0];
        for (uint256 k; k < 4; k++) {
            hooks[k] = new ThirdHook(address(pools), answers[k]);
            _fundAll(address(hooks[k]), toks, 1e30);
        }
        _newPool(toks, _weights3(), FEE, 1, _units3(1000, 1000, 2000));
        _newPool(_two(0, 1), _equal(2), FEE, 2, _units(1000, 1000));
        _newPool(_two(1, 2), _equal(2), FEE, 3, _units(1000, 1000));
        _newPool(_two(0, 2), _equal(2), FEE, 0, _units(1000, 1000));
        _newPool(_two(0, 1), _equal(2), 1e16, 1, _units(800, 800));
        _newPool(_two(1, 2), _equal(2), FEE, 4, _units(1000, 1000));
        _fundAll(address(this), toks, 1e40);
        _fundAll(alice, toks, 1e30);
        _fundAll(bob, toks, 1e30);
        for (uint256 id = 1; id <= 6; id++) {
            uint256 each = _share(id).balanceOf(address(this)) / 5;
            _share(id).transfer(alice, each);
            _share(id).transfer(bob, each);
            // Hooks hold shares of the pools they may trade, so their exits can succeed.
            for (uint256 k; k < 4; k++) {
                if (_hookMask(k) & (1 << id) != 0) {
                    _share(id).transfer(address(hooks[k]), each / 4);
                }
            }
        }
        assertTrue(pools.pool(2).callsBefore, "hook 1 before");
        assertFalse(pools.pool(2).callsAfter, "hook 1 not after");
        assertFalse(pools.pool(3).callsBefore, "hook 2 not before");
        assertTrue(pools.pool(3).callsAfter, "hook 2 after");
    }

    function _newPool(
        address[] memory list,
        uint256[] memory w,
        uint256 fee,
        uint256 hookPlusOne,
        uint256[] memory units
    ) internal {
        address hook = hookPlusOne == 0 ? address(0) : address(hooks[hookPlusOne - 1]);
        uint256 id = _create(list, w, fee, hook, 0);
        _start(id, units, 1e24);
        hookOf[id] = hookPlusOne;
    }

    function _two(uint256 i, uint256 j) internal view returns (address[] memory list) {
        list = new address[](2);
        list[0] = toks[i];
        list[1] = toks[j];
    }

    function _units3(uint256 a, uint256 b, uint256 c)
        internal
        pure
        returns (uint256[] memory l)
    {
        l = new uint256[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    /// Pools a hook may trade from inside its call: its own and the hookless pool 4.
    function _hookMask(uint256 k) internal view returns (uint256 mask) {
        mask = 1 << 4;
        for (uint256 id = 1; id <= 6; id++) {
            if (hookOf[id] == k + 1) mask |= 1 << id;
        }
    }

    function _has(uint256 id, address token) internal view returns (bool) {
        address[] memory list = pools.tokens(id);
        for (uint256 i; i < list.length; i++) {
            if (list[i] == token) return true;
        }
        return false;
    }

    /// A pool in `mask` that lists `must` (any pool in `mask` when `must` is zero).
    function _pick(uint256 seed, uint256 mask, address must) internal view returns (uint256) {
        uint256[] memory found = new uint256[](6);
        uint256 n;
        for (uint256 id = 1; id <= 6; id++) {
            if (mask & (1 << id) == 0) continue;
            if (must != address(0)) {
                if (!_has(id, must)) continue;
            }
            found[n] = id;
            n++;
        }
        if (n == 0) return 0;
        return found[seed % n];
    }

    // ------------------------------------------------------------- random steps and acts

    function _randStep(uint256 seed, address prevOut, uint256 mask)
        internal
        view
        returns (IndexPools.Step memory step)
    {
        address must = (seed >> 20) % 3 == 0 ? prevOut : address(0);
        step.id = _pick(seed, mask, must);
        if (step.id == 0) {
            must = address(0);
            step.id = _pick(seed, mask, address(0));
        }
        address[] memory list = pools.tokens(step.id);
        uint256 i = (seed >> 3) % list.length;
        for (uint256 k; k < list.length; k++) {
            if (list[k] == must) i = k;
        }
        uint256 j = (i + 1 + (seed >> 6) % (list.length - 1)) % list.length;
        step.exactIn = (seed >> 9) & 1 == 0;
        uint256 bal = pools.balances(step.id)[step.exactIn ? i : j];
        step.amount = bal * (1 + (seed >> 10) % 15) / 100 + 1;
        step.tokenIn = list[i];
        step.tokenOut = list[j];
        if (must != address(0)) {
            step.amount = CHAIN_AMOUNT;
            step.exactIn = true;
        }
        step.limit = step.exactIn ? 0 : FAR;
    }

    function _steps(uint256 seed, uint256 n, uint256 mask)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](n);
        address prevOut;
        for (uint256 i; i < n; i++) {
            steps[i] = _randStep(uint256(keccak256(abi.encode(seed, i))), prevOut, mask);
            prevOut = steps[i].tokenOut;
        }
    }

    /// Mostly swaps on pools the hook may trade, sometimes a join or exit of its own, and
    /// one time in eight a pool it may not trade (`HookNested`).
    function _act(uint256 seed, uint256 k) internal view returns (bytes memory) {
        uint256 mask = (seed >> 16) % 8 == 0 ? ALL_POOLS : _hookMask(k);
        uint256 kind = (seed >> 8) % 8;
        address hook = address(hooks[k]);
        if (kind < 6) {
            IndexPools.Step[] memory steps = _steps(seed >> 24, 1 + seed % 3, mask);
            return abi.encodeCall(IIndexPools.swap, (steps, hook, FAR));
        }
        uint256 id = _pick(seed >> 24, _hookMask(k), address(0));
        uint256 count = pools.tokens(id).length;
        if (kind == 6) {
            uint256 shares = pools.totalSupply(id) / 200;
            return abi.encodeCall(IIndexPools.join, (id, shares, _maxes(count), FAR));
        }
        uint256 held = _share(id).balanceOf(hook) / 2;
        return
            abi.encodeCall(IIndexPools.exit, (id, held, _zeros(count), new address[](0), FAR));
    }

    function _acts(uint256 seed, uint256 k) internal view returns (bytes[] memory list) {
        list = new bytes[](seed % 3);
        for (uint256 i; i < list.length; i++) {
            list[i] = _act(uint256(keccak256(abi.encode(seed, i))), k);
        }
    }

    function _arm(uint256 seed) internal {
        for (uint256 k; k < 4; k++) {
            uint256 s = uint256(keccak256(abi.encode(seed, k)));
            hooks[k].arm(_acts(s, k), _acts(s >> 128, k), (s >> 64) % 6 == 0);
        }
    }

    function _hookTotals() internal view returns (uint256 ok, uint256 all) {
        for (uint256 k; k < 4; k++) {
            uint256 good = hooks[k].okCount();
            ok += good;
            all += good + hooks[k].failCount();
        }
    }

    /// `pools[id].levelWindows` (mapping at slot 6, field at struct slot 4).
    function _windows(uint256 id) internal view returns (uint256) {
        uint256 base = uint256(keccak256(abi.encode(id, uint256(6))));
        return uint256(vm.load(address(pools), bytes32(base + 4)));
    }

    /// Steps whose outgoing token surely has this window's level stored when the step runs
    /// (before the call, or written by an earlier step of the call): a lower bound on the
    /// steps that take the lazy path, since hook trades are not counted.
    function _lazyAtLeast(IndexPools.Step[] memory steps) internal view returns (uint256 n) {
        uint256 window = block.timestamp / 1 days + 1;
        bytes32[] memory touched = new bytes32[](steps.length * 2);
        for (uint256 i; i < steps.length; i++) {
            bytes32 key = keccak256(abi.encode(steps[i].id, steps[i].tokenOut));
            uint256 index = _indexIn(steps[i].id, steps[i].tokenOut);
            bool lazy = (_windows(steps[i].id) >> (32 * index)) & 0xffffffff == window;
            for (uint256 k; k < i * 2; k++) {
                if (touched[k] == key) lazy = true;
            }
            if (lazy) n++;
            touched[i * 2] = key;
            touched[i * 2 + 1] = keccak256(abi.encode(steps[i].id, steps[i].tokenIn));
        }
    }

    function _indexIn(uint256 id, address token) internal view returns (uint256) {
        address[] memory list = pools.tokens(id);
        for (uint256 i; i < list.length; i++) {
            if (list[i] == token) return i;
        }
        revert("token");
    }

    // ------------------------------------------------------------- random actions

    function _action(uint256 seed) internal {
        uint256 kind = seed % 12;
        seed >>= 8;
        if (kind < 6) {
            _actHookedSwap(seed);
        } else if (kind < 8) {
            _actWarp(seed);
        } else if (kind == 8) {
            _actJoin(seed);
        } else if (kind == 9) {
            _actExit(seed);
        } else if (kind == 10) {
            _actCollect(seed);
        } else {
            _actDonateOrMove(seed);
        }
    }

    function _actHookedSwap(uint256 seed) internal {
        _arm(uint256(keccak256(abi.encode(seed, "arm"))));
        IndexPools.Step[] memory steps = _steps(seed >> 8, 1 + seed % 4, ALL_POOLS);
        bytes memory data = abi.encodeCall(IIndexPools.swap, (steps, address(this), FAR));
        (uint256 okBefore, uint256 allBefore) = _hookTotals();
        uint256 lazy = _lazyAtLeast(steps);
        bool ok;
        if ((seed >> 4) % 6 == 0) {
            // A hook's own swap: its pools skip it, other hooked pools still call theirs.
            address hook = address(hooks[(seed >> 200) % 4]);
            (ok,) = _diff(address(this), hook, abi.encodeCall(ThirdHook.exec, (data)));
        } else {
            (ok,) = _diff(address(this), address(pools), data);
        }
        if (ok) lazySteps += lazy;
        (uint256 okAfter, uint256 allAfter) = _hookTotals();
        nestedOk += okAfter - okBefore;
        nestedAll += allAfter - allBefore;
    }

    /// Same window, a window boundary one to three seconds ahead, next and skipped windows.
    function _actWarp(uint256 seed) internal {
        uint256 kind = seed % 5;
        uint256 r = seed >> 8;
        uint256 t = block.timestamp;
        if (kind == 0) vm.warp(t + r % 600);
        if (kind == 1) vm.warp(t + 1 days);
        if (kind == 2) vm.warp(t + 2 days + r % 1 days);
        if (kind == 3) vm.warp(t + r % 30 hours);
        if (kind == 4) {
            uint256 edge = (t / 1 days + 1) * 1 days - 1 - r % 3;
            if (edge > t) vm.warp(edge);
        }
    }

    function _held(address who, address[] memory list)
        internal
        view
        returns (uint256[] memory out)
    {
        out = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            out[i] = ERC20(list[i]).balanceOf(who) + pools.deferred(who, list[i]);
        }
    }

    /// `previewJoin` must equal what `join` takes.
    function _actJoin(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = 1 + (seed >> 4) % 6;
        uint256 shares = pools.totalSupply(id) * (1 + (seed >> 8) % 10) / 100;
        uint256[] memory preview = pools.previewJoin(id, shares);
        address[] memory list = pools.tokens(id);
        uint256[] memory before = _held(who, list);
        bytes memory data =
            abi.encodeCall(IIndexPools.join, (id, shares, _maxes(list.length), FAR));
        (bool ok,) = _diff(who, address(pools), data);
        if (!ok) return;
        uint256[] memory afterJoin = _held(who, list);
        for (uint256 i; i < list.length; i++) {
            assertEq(before[i] - afterJoin[i], preview[i], "previewJoin");
        }
    }

    /// `previewExit` must equal what `exit` pays or defers.
    function _actExit(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = 1 + (seed >> 4) % 6;
        address[] memory list = pools.tokens(id);
        uint256 shares = _share(id).balanceOf(who) * (1 + (seed >> 8) % 100) / 100;
        address[] memory deferring = new address[]((seed >> 16) % 3 == 0 ? 1 : 0);
        if (deferring.length != 0) deferring[0] = list[(seed >> 20) % list.length];
        uint256[] memory preview = pools.previewExit(id, shares);
        uint256[] memory before = _held(who, list);
        bytes memory data = abi.encodeCall(
            IIndexPools.exit, (id, shares, _zeros(list.length), deferring, FAR)
        );
        (bool ok,) = _diff(who, address(pools), data);
        if (!ok) return;
        uint256[] memory afterExit = _held(who, list);
        for (uint256 i; i < list.length; i++) {
            assertEq(afterExit[i] - before[i], preview[i], "previewExit");
        }
    }

    /// `earned` must equal what `collect` pays, token by token.
    function _actCollect(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = 1 + (seed >> 4) % 6;
        address[] memory list = pools.tokens(id);
        uint256[] memory due = pools.earned(id, who);
        bytes memory data = abi.encodeCall(IIndexPools.collect, (id, list));
        (bool ok, bytes memory ret) = _diff(who, address(pools), data);
        assertTrue(ok, "collect");
        uint256[] memory got = abi.decode(ret, (uint256[]));
        for (uint256 i; i < list.length; i++) {
            assertEq(got[i], due[i], "earned vs collect");
        }
    }

    function _actDonateOrMove(uint256 seed) internal {
        uint256 id = 1 + (seed >> 4) % 6;
        if (seed % 2 == 0) {
            address token = toks[(seed >> 8) % 3];
            uint256 gift = 1e15 * (1 + (seed >> 12) % 1_000_000);
            bytes memory data = abi.encodeCall(IIndexPools.donate, (id, token, gift));
            _diff(address(this), address(pools), data);
            return;
        }
        address from = actors[(seed >> 8) % actors.length];
        address to = actors[(seed >> 12) % actors.length];
        address share = address(_share(id));
        uint256 amount = ERC20(share).balanceOf(from) * ((seed >> 16) % 101) / 100;
        _diff(from, share, abi.encodeCall(ERC20.transfer, (to, amount)));
    }

    // ------------------------------------------------------------- hooked fuzz

    function testFuzz_thirdHookedSequences(uint256 seed) public {
        _run(seed, 60);
    }

    function _run(uint256 seed, uint256 actions) internal {
        _world();
        assertEq(_windows(1), 0, "no level yet");
        for (uint256 i; i < actions; i++) {
            // Nothing an action allocates outlives it, so its memory is reused (the state
            // diffs are large and memory cost grows with the square of its size).
            uint256 free;
            assembly ("memory-safe") {
                free := mload(0x40)
            }
            _action(uint256(keccak256(abi.encode(seed, i))));
            assembly ("memory-safe") {
                mstore(0x40, free)
            }
        }
        emit log_named_uint("lazy steps (at least)", lazySteps);
        emit log_named_uint("calls", calls);
        emit log_named_uint("succeeded", passed);
        emit log_named_uint("hook acts", nestedAll);
        emit log_named_uint("hook acts succeeded", nestedOk);
        assertGt(passed * 4, calls, "mostly reverting");
        assertGt(nestedOk * 4, nestedAll, "hook acts mostly reverting");
    }

    // ------------------------------------------------------------- one wei at the floor

    function _out(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
        pure
        returns (IndexPools.Step memory)
    {
        return IndexPools.Step(id, tokenIn, tokenOut, amount, false, FAR);
    }

    function _swapBytes(IndexPools.Step memory step, address recipient)
        internal
        pure
        returns (bytes memory)
    {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = step;
        return abi.encodeCall(IIndexPools.swap, (steps, recipient, FAR));
    }

    function _armOne(uint256 k, bytes memory act, bool beforeSide) internal {
        bytes[] memory one = new bytes[](1);
        one[0] = act;
        bytes[] memory none = new bytes[](0);
        if (beforeSide) hooks[k].arm(one, none, true);
        else hooks[k].arm(none, one, true);
        hooks[k].setOnce();
    }

    function _swapSteps(IndexPools.Step[] memory steps) internal returns (bool, bytes memory) {
        bytes memory data = abi.encodeCall(IIndexPools.swap, (steps, address(this), FAR));
        return _diff(address(this), address(pools), data);
    }

    /// Pool 2 [a,b] in a fresh window at 1000e18 of b: 200e18 out of b writes the level
    /// (by the user's first step, or by hook 1's `beforeSwap`), then `100e18 + extra` out
    /// lands exactly on 70% of the level, or one wei under.
    function _currentEdge(bool viaHook, uint256 extra) internal returns (bool, bytes memory) {
        address a = toks[0];
        address b = toks[1];
        assertEq(pools.balances(2)[1], 1000e18, "fresh");
        IndexPools.Step memory first = _out(2, a, b, 200e18);
        IndexPools.Step memory last = _out(2, a, b, 100e18 + extra);
        IndexPools.Step[] memory steps = new IndexPools.Step[](viaHook ? 1 : 2);
        steps[steps.length - 1] = last;
        if (viaHook) _armOne(1, _swapBytes(first, address(hooks[1])), true);
        else steps[0] = first;
        return _swapSteps(steps);
    }

    function test_thirdCurrentLevelOneWei() public {
        _world();
        for (uint256 v; v < 2; v++) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes memory ret) = _currentEdge(v == 0, 0);
            assertTrue(ok, string(ret));
            assertEq(pools.balances(2)[1], 700e18, "on the floor");
            assertEq(_windows(2), (block.timestamp / 1 days + 1) * (1 + (1 << 32)), "levels");
            if (v == 0) assertTrue(hooks[1].lastOk(), "hook trade");
            vm.revertToState(snap);
            (ok, ret) = _currentEdge(v == 0, 1);
            assertFalse(ok);
            assertEq(_selector(ret), IndexPoolsState.OutflowLimit.selector);
            vm.revertToState(snap);
        }
    }

    /// Pool 3 [b,c] (hook 2, after only): the user takes 200e18 of c, then hook 2's
    /// `afterSwap` takes `100e18 + extra` on the lazy path.
    function test_thirdAfterHookOneWei() public {
        _world();
        address b = toks[1];
        address c = toks[2];
        for (uint256 extra; extra < 2; extra++) {
            uint256 snap = vm.snapshotState();
            _armOne(2, _swapBytes(_out(3, b, c, 100e18 + extra), address(hooks[2])), false);
            IndexPools.Step[] memory steps = new IndexPools.Step[](1);
            steps[0] = _out(3, b, c, 200e18);
            (bool ok, bytes memory ret) = _swapSteps(steps);
            if (extra == 0) {
                assertTrue(ok, string(ret));
                assertEq(pools.balances(3)[1], 700e18, "on the floor");
            } else {
                assertFalse(ok);
                assertEq(_innerSelector(ret), IndexPoolsState.OutflowLimit.selector);
            }
            vm.revertToState(snap);
        }
    }

    /// Pool 2: b is first touched at 1000e18 in one window and pushed up; in the next window
    /// the current level is higher, so ending at 700e18 fails it and passes only on the
    /// previous level; one wei lower fails both.
    function _previousSetup() internal returns (uint256 high) {
        _world();
        address a = toks[0];
        address b = toks[1];
        for (uint256 i; i < 2; i++) {
            IndexPools.Step[] memory one = new IndexPools.Step[](1);
            one[0] = IndexPools.Step(2, b, a, 150e18, true, 0);
            (bool ok, bytes memory ret) = _swapSteps(one);
            assertTrue(ok, string(ret));
        }
        vm.warp(block.timestamp + 1 days);
        high = pools.balances(2)[1];
        assertGt(high * 70, 700e18 * 100, "current level fails at 700e18");
    }

    function _previousEdge(bool viaHook, uint256 less) internal returns (bool, bytes memory) {
        address a = toks[0];
        address b = toks[1];
        uint256 bal = pools.balances(2)[1];
        uint256 target = 700e18 - less;
        IndexPools.Step[] memory steps = new IndexPools.Step[](8);
        uint256 n;
        IndexPools.Step memory first = _out(2, a, b, bal / 5);
        if (viaHook) _armOne(1, _swapBytes(first, address(hooks[1])), true);
        else steps[n++] = first;
        bal -= bal / 5;
        while (bal - target > bal / 5) {
            steps[n++] = _out(2, a, b, bal / 5);
            bal -= bal / 5;
        }
        steps[n++] = _out(2, a, b, bal - target);
        assembly ("memory-safe") {
            mstore(steps, n)
        }
        return _swapSteps(steps);
    }

    function test_thirdPreviousLevelOneWei() public {
        _previousSetup();
        for (uint256 v; v < 2; v++) {
            uint256 snap = vm.snapshotState();
            (bool ok, bytes memory ret) = _previousEdge(v == 0, 0);
            assertTrue(ok, string(ret));
            assertEq(pools.balances(2)[1], 700e18, "on the previous floor");
            vm.revertToState(snap);
            (ok, ret) = _previousEdge(v == 0, 1);
            assertFalse(ok);
            assertEq(_selector(ret), IndexPoolsState.OutflowLimit.selector);
            vm.revertToState(snap);
        }
    }

    // ------------------------------------------------------------- fallback reach

    /// What the fallback can reach that it should not: `_auxConfig` once deployed, empty
    /// calldata, an unknown selector and ether all revert with no data.
    function test_thirdFallbackReach() public {
        bytes[3] memory probes = [
            abi.encodeWithSignature("_auxConfig()"),
            bytes(""),
            abi.encodeWithSignature("initialize(string,string)", "x", "y")
        ];
        for (uint256 i; i < 3; i++) {
            (bool ok, bytes memory ret) = address(pools).call(probes[i]);
            assertFalse(ok);
            assertEq(ret.length, 0, "no data");
        }
        (bool sent,) = address(pools).call{ value: 1 }("");
        assertFalse(sent, "no ether");
    }

    // ------------------------------------------------------------- nested, hooked

    /// Inner B [x,y] (no hook) and outer A [S_B, x] on a hook that trades B and A from inside
    /// both calls. Each round: hook trades, a two-step user swap on A, donations to both,
    /// six hours. Then `earned` on the outer pool (its inner-pass-through view maths) must
    /// equal what `collect` pays for every fee token, for every holder.
    function test_thirdNestedHookedEarned() public {
        address[] memory xy = _tokens(_same(18, 2));
        uint256 idB = _poolWithTokens(xy, _equal(2), _units(1000, 1000), FEE);
        address shareB = pools.pool(idB).share;
        ThirdHook h = new ThirdHook(address(pools), 0);
        uint256 idA = _create(_pairSorted(shareB, xy[0]), _equal(2), FEE, address(h), 0);
        _nestedStart(idA, idB, h, xy);
        for (uint256 r; r < 3; r++) {
            _nestedRound(idA, idB, h, xy, shareB);
        }
        address[] memory fees = nested.feeTokens(idA);
        assertEq(fees.length, 3, "S_B, x, y");
        for (uint256 a; a < actors.length; a++) {
            uint256[] memory due = pools.earned(idA, actors[a]);
            bytes memory data = abi.encodeCall(IIndexPools.collect, (idA, fees));
            (bool ok, bytes memory ret) = _diff(actors[a], address(pools), data);
            assertTrue(ok, "collect");
            uint256[] memory got = abi.decode(ret, (uint256[]));
            for (uint256 i; i < fees.length; i++) {
                assertEq(got[i], due[i], "outer earned vs collect");
                assertGt(got[i], 0, "every fee token pays");
            }
        }
        assertTrue(h.okCount() > 0, "hook traded");
        assertEq(h.failCount(), 0, "no hook trade failed");
    }

    function _nestedStart(uint256 idA, uint256 idB, ThirdHook h, address[] memory xy) internal {
        address shareB = pools.pool(idB).share;
        address[] memory listA = pools.tokens(idA);
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        uint256[] memory amounts = new uint256[](2);
        amounts[_indexOf(listA, shareB)] = 3e23;
        amounts[_indexOf(listA, xy[0])] = 600e18;
        pools.start(idA, amounts, 1e24, FAR);
        _fundAll(address(h), xy, 1e30);
        IndexShare(shareB).transfer(address(h), 1e23);
        vm.prank(address(h));
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        for (uint256 a = 1; a < actors.length; a++) {
            _share(idA).transfer(actors[a], 2e23);
        }
    }

    function _nestedRound(
        uint256 idA,
        uint256 idB,
        ThirdHook h,
        address[] memory xy,
        address shareB
    ) internal {
        bytes[] memory pre = new bytes[](2);
        pre[0] = _swapBytes(IndexPools.Step(idB, xy[0], xy[1], 20e18, true, 0), address(h));
        pre[1] = _swapBytes(_out(idA, xy[0], shareB, 1e22), address(h));
        bytes[] memory post = new bytes[](1);
        post[0] = _swapBytes(IndexPools.Step(idB, xy[1], xy[0], 20e18, true, 0), address(h));
        h.arm(pre, post, true);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = IndexPools.Step(idA, shareB, xy[0], 1e22, true, 0);
        steps[1] = IndexPools.Step(idA, xy[0], shareB, CHAIN_AMOUNT, true, 0);
        (bool ok, bytes memory ret) = _swapSteps(steps);
        assertTrue(ok, string(ret));
        pools.donate(idA, xy[0], 5e18);
        pools.donate(idA, shareB, 5e21);
        pools.donate(idB, xy[1], 5e18);
        vm.warp(block.timestamp + 6 hours);
    }
}
