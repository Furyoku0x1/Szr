// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IIndexHookCalls } from "../../src/interfaces/IIndexHook.sol";
import { IIndexPoolsHook } from "../../src/interfaces/IIndexPoolsHook.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IIndexPools, IndexPoolsWorld } from "./IndexPoolsWorld.sol";

/// One recorded hook call: what the hook was given, who called it, and the first stored
/// balance of the pool as the hook saw it.
struct HookCall {
    bool before;
    uint256 id;
    address caller;
    address sender;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 amountOut;
    uint256 bal0;
}

/// @notice Shared append-only log, so the order of calls across several hooks can be checked.
contract HookLog {
    HookCall[] internal entries;

    function push(HookCall calldata entry) external {
        entries.push(entry);
    }

    function length() external view returns (uint256) {
        return entries.length;
    }

    function get(uint256 index) external view returns (HookCall memory) {
        return entries[index];
    }
}

/// @notice Calls whatever it is told to, so the caller seen by the target is this contract.
contract PoolsRelay {
    function go(address target, bytes calldata data)
        external
        returns (bool ok, bytes memory ret)
    {
        (ok, ret) = target.call(data);
    }
}

/// @notice A hook for `IndexPools` that behaves as told on each side: records, reverts, burns
/// all its gas, refuses, returns huge data, works honestly, or fails when short of gas. It can
/// also make one call into the singleton from inside either hook call, directly or through a
/// relay, and keeps the result.
contract PoolsHook is IIndexPoolsHook, IIndexHookCalls {
    enum Mode {
        Record,
        Revert,
        Burn,
        Huge,
        HugeRevert,
        Block,
        BlockLong,
        BlockShort,
        ReturnBlocked,
        HugeBlocked,
        Other,
        Honest,
        ShortFails,
        ActBurn
    }

    error Other();

    IIndexPools public immutable pools;
    PoolsRelay public immutable relay;
    HookLog public log;
    uint256 public answer;
    Mode public beforeMode;
    Mode public afterMode;
    /// `ShortFails` reverts when it is handed less than this minus 3,000.
    uint256 public expected;
    /// `Honest` reverts below `need` and then does `work` gas of work.
    uint256 public need;
    uint256 public work;
    bool public recordFull;
    bool public viaRelay;
    bytes public actBefore;
    bytes public actAfter;
    uint256 public beforeCount;
    uint256 public afterCount;
    uint256 public beforeGas;
    uint256 public afterGas;
    uint256 public acts;
    bool public actOk;
    bytes public actRet;
    HookCall[] internal recorded;

    constructor(IIndexPools pools_) {
        pools = pools_;
        relay = new PoolsRelay();
    }

    function indexHookCalls() external view returns (uint256) {
        return answer;
    }

    function setAnswer(uint256 answer_) external {
        answer = answer_;
    }

    function setModes(Mode before_, Mode after_) external {
        beforeMode = before_;
        afterMode = after_;
    }

    function setMode(Mode both) external {
        beforeMode = both;
        afterMode = both;
    }

    function setExpected(uint256 expected_) external {
        expected = expected_;
    }

    function setHonest(uint256 need_, uint256 work_) external {
        need = need_;
        work = work_;
    }

    function setLog(HookLog log_) external {
        log = log_;
    }

    function setRecordFull(bool full) external {
        recordFull = full;
    }

    function setAct(bytes calldata before_, bytes calldata after_, bool relayed) external {
        actBefore = before_;
        actAfter = after_;
        viaRelay = relayed;
    }

    function recordedCall(uint256 index) external view returns (HookCall memory) {
        return recorded[index];
    }

    function recordedLength() external view returns (uint256) {
        return recorded.length;
    }

    /// Makes `data` a call from this hook into the singleton, as the pool's own hook.
    function asHook(bytes calldata data) external returns (bool ok, bytes memory ret) {
        (ok, ret) = address(pools).call(data);
    }

    function beforeSwap(uint256 id, address sender, address tokenIn, address tokenOut)
        external
    {
        _hook(true, HookCall(true, id, msg.sender, sender, tokenIn, tokenOut, 0, 0, 0));
    }

    function afterSwap(
        uint256 id,
        address sender,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut
    ) external {
        _hook(
            false,
            HookCall(false, id, msg.sender, sender, tokenIn, tokenOut, amountIn, amountOut, 0)
        );
    }

    function _hook(bool isBefore, HookCall memory call_) internal {
        uint256 entry = gasleft();
        Mode mode = isBefore ? beforeMode : afterMode;
        _failing(mode, entry);
        _record(isBefore, entry, call_);
        _act(isBefore ? actBefore : actAfter);
        _tail(mode);
    }

    function _failing(Mode mode, uint256 entry) internal view {
        if (mode == Mode.Revert) revert("hook");
        if (mode == Mode.Burn) _spin();
        if (mode == Mode.Other) revert Other();
        if (mode == Mode.Block) revert IIndexPoolsHook.Blocked();
        if (mode == Mode.ShortFails) {
            if (entry + 3000 < expected) revert("short");
        }
        if (mode == Mode.Honest) _honest();
        uint256 selector = uint32(IIndexPoolsHook.Blocked.selector);
        assembly ("memory-safe") {
            mstore(0, shl(224, selector))
            if eq(mode, 4) { revert(0, 100000) }
            if eq(mode, 6) { revert(0, 5) }
            if eq(mode, 7) { revert(0, 3) }
            if eq(mode, 9) { revert(0, 100000) }
        }
    }

    function _honest() internal view {
        if (gasleft() < need) revert("short");
        uint256 stop = gasleft() - work;
        while (gasleft() > stop) { }
    }

    function _tail(Mode mode) internal pure {
        if (mode == Mode.ActBurn) _spin();
        uint256 selector = uint32(IIndexPoolsHook.Blocked.selector);
        assembly ("memory-safe") {
            mstore(0, shl(224, selector))
            if eq(mode, 3) { return(0, 200000) }
            if eq(mode, 8) { return(0, 4) }
        }
    }

    function _record(bool isBefore, uint256 entry, HookCall memory call_) internal {
        if (isBefore) {
            beforeCount++;
            beforeGas = entry;
        } else {
            afterCount++;
            afterGas = entry;
        }
        if (!recordFull) {
            if (address(log) == address(0)) return;
        }
        call_.bal0 = pools.balances(call_.id)[0];
        if (recordFull) recorded.push(call_);
        if (address(log) != address(0)) log.push(call_);
    }

    function _act(bytes memory data) internal {
        if (data.length == 0) return;
        acts++;
        if (viaRelay) {
            (actOk, actRet) = relay.go(address(pools), data);
        } else {
            (actOk, actRet) = address(pools).call(data);
        }
    }

    function _spin() internal pure {
        uint256 spin;
        while (true) {
            spin++;
        }
    }
}

/// @notice A hook with only the two swap calls and no `indexHookCalls()` at all.
contract PoolsPlainHook is IIndexPoolsHook {
    uint256 public beforeCount;
    uint256 public afterCount;

    function beforeSwap(uint256, address, address, address) external {
        beforeCount++;
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        afterCount++;
    }
}

/// @notice A hook whose `indexHookCalls()` misbehaves in a chosen way.
contract PoolsDoubtfulHook is IIndexPoolsHook {
    enum Kind {
        Revert,
        Burn,
        SlowOne,
        RawBytes,
        WriteState
    }

    Kind public immutable kind;
    uint256 public immutable rawLen;
    uint256 public written;
    uint256 public beforeCount;
    uint256 public afterCount;

    constructor(Kind kind_, uint256 rawLen_) {
        kind = kind_;
        rawLen = rawLen_;
    }

    function indexHookCalls() external returns (uint256) {
        if (kind == Kind.Revert) revert("nope");
        if (kind == Kind.Burn) {
            uint256 spin;
            while (true) {
                spin++;
            }
        }
        if (kind == Kind.SlowOne) {
            uint256 start = gasleft();
            while (start - gasleft() < 40_000) { }
            return 1;
        }
        if (kind == Kind.WriteState) {
            written = 1;
            return 1;
        }
        uint256 len = rawLen;
        // 1 in the first word and in the last byte, so a caller that skipped the length
        // check would read a short or overlong return as 1.
        assembly {
            mstore(0, 1)
            if gt(len, 0) { mstore8(sub(len, 1), 1) }
            return(0, len)
        }
    }

    function beforeSwap(uint256, address, address, address) external {
        beforeCount++;
    }

    function afterSwap(uint256, address, address, address, uint256, uint256) external {
        afterCount++;
    }
}

/// @notice Makes several swaps in one transaction, so transient state carries between them.
contract PoolsDriver {
    IIndexPools public immutable pools;

    constructor(IIndexPools pools_) {
        pools = pools_;
    }

    function approve(address token) external {
        ERC20(token).approve(address(pools), type(uint256).max);
    }

    /// The first swap may fail; the second runs either way and must not be refused.
    function swapThen(IndexPools.Step[] calldata first, IndexPools.Step[] calldata second)
        external
        returns (bool firstOk, bytes memory firstError)
    {
        try pools.swap(first, address(this), type(uint256).max) {
            firstOk = true;
        } catch (bytes memory err) {
            firstError = err;
        }
        pools.swap(second, address(this), type(uint256).max);
    }
}

/// @notice Writes one new storage slot, to tell which gas rules the tests run under.
contract HooksRuleProbe {
    uint256 public slot;

    function write() external {
        slot = 1;
    }
}

/// @notice Shared helpers for the hook and gas-rule suites.
abstract contract IndexPoolsHooksBase is IndexPoolsWorld {
    address internal alice = makeAddr("alice");
    bool internal amsterdam;
    /// Hook allowances: a new storage slot costs about 131,000 under EIP-8037, so a hook that
    /// records its calls needs much more than it does today.
    uint32 internal gasBig;
    uint32 internal gasSmall;

    function setUp() public virtual override {
        super.setUp();
        HooksRuleProbe probe = new HooksRuleProbe();
        uint256 before = gasleft();
        probe.write();
        amsterdam = before - gasleft() > 100_000;
        gasBig = amsterdam ? 6_000_000 : 1_000_000;
        gasSmall = amsterdam ? 3_000_000 : 500_000;
    }

    function _newHook() internal returns (PoolsHook) {
        return new PoolsHook(pools);
    }

    /// A started pool on `list` with `hook`, approved or open, its hook funded for acts.
    function _make(address[] memory list, address hook, uint32 gas, bool approved)
        internal
        returns (uint256 id)
    {
        if (approved) pools.setHookApproved(hook, gas);
        else pools.setOpenHooks(true);
        id = pools.create("Index", "IDX", list, _equal(list.length), FEE, hook, gas);
        _start(id, _units(1e6, 1e6), 1e24);
        _fundAll(address(this), list, 1e40);
        _fundAll(hook, list, 1e30);
    }

    function _fresh(address hook, uint32 gas, bool approved)
        internal
        returns (uint256 id, address[] memory list)
    {
        list = _tokens(_same(18, 2));
        id = _make(list, hook, gas, approved);
    }

    function _one(uint256 id, address[] memory list, uint256 amount)
        internal
        pure
        returns (IndexPools.Step[] memory)
    {
        return _singleStep(id, list[0], list[1], amount, true);
    }

    function _swapData(IndexPools.Step[] memory steps) internal view returns (bytes memory) {
        return abi.encodeCall(IndexPools.swap, (steps, address(this), FAR));
    }

    /// Calls the singleton with exactly `gas`, then undoes everything.
    function _probe(bytes memory data, uint256 gas)
        internal
        returns (bool ok, bytes memory ret)
    {
        uint256 snapshot = vm.snapshotState();
        (ok, ret) = address(pools).call{ gas: gas }(data);
        vm.revertToState(snapshot);
    }

    /// The least gas in `[low, high]` at which the call succeeds, by bisection.
    function _search(bytes memory data, uint256 low, uint256 high) internal returns (uint256) {
        (bool okTop,) = _probe(data, high);
        assertTrue(okTop, "upper gas bound passes");
        while (low + 1 < high) {
            uint256 middle = (low + high) / 2;
            (bool ok,) = _probe(data, middle);
            if (ok) high = middle;
            else low = middle;
        }
        return high;
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 selector) {
        if (ret.length < 4) return bytes4(0);
        assembly ("memory-safe") {
            selector := mload(add(ret, 32))
        }
    }

    function _full(uint256 hookGas) internal view returns (uint256) {
        return hookGas * 64 / 63 + pools.HOOK_CALL_GAS();
    }

    function _swapAs(address who, IndexPools.Step[] memory steps)
        internal
        returns (uint256[] memory ins, uint256[] memory outs)
    {
        vm.prank(who);
        return pools.swap(steps, who, FAR);
    }
}
