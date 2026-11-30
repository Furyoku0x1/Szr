// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, stdError } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexToken } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, section B: the simulator in
/// `tools/index_pool_sim.py` is exact. Each recorded sequence is replayed on a real pool,
/// and after every op (swaps both ways, joins, exits, donations, time) the pool's balances,
/// the protocol's cut and the share supply must be what the simulator computed, and every
/// op the simulator refused must revert. Sequences from `firstExtended` on add three actors,
/// exits deferring tokens, both kinds of claim, protocol payments, a second start, and pools
/// next to the uint128 cap; after every op of every sequence each token's unreleased amount,
/// the pool's real balance and every actor's deferred amount must match too. Every refused
/// op must revert with exactly the error the simulator recorded in `reason`, a code into the
/// fixture's `reasons` table; sequences from `firstReasons` on reach the refusals the random
/// ones never do. Sequences from `firstTransfers` on move shares between the actors
/// (`transfer`, kind 10), start again as a holder who is not the creator, and name token
/// index `n`, one past the pool's last, which the replay sends as `UNKNOWN`; after every op
/// each actor's share balance must match `holdings`. `unstarted` holds calls on pools never
/// started. Not modelled, so never in the fixture: `LengthMismatch` (every array has the
/// pool's length), deadlines, slippage limits, hooks and the constructor's errors.
/// Regenerate with `python3 tools/index_pool_sim.py sequences 300`.
contract IndexPoolMathSequencesTest is Test {
    uint256 internal constant START = 1_700_000_000;
    uint256 internal constant SWAP_IN = 0;
    uint256 internal constant SWAP_OUT = 1;
    uint256 internal constant JOIN = 2;
    uint256 internal constant EXIT = 3;
    uint256 internal constant DONATE = 4;
    uint256 internal constant WARP = 5;
    uint256 internal constant CLAIM = 7;
    uint256 internal constant PAY_PROTOCOL = 8;
    uint256 internal constant START_AGAIN = 9;
    uint256 internal constant TRANSFER = 10;
    uint256 internal constant ACTORS = 3;
    uint256 internal constant PARTS = 20;
    // `recipient` codes of a claim beyond the actors 0-2.
    uint256 internal constant SELF = 3;
    uint256 internal constant ZERO_RECIPIENT = 4;
    uint256 internal constant REASON_COUNT = 23;
    /// What token index `n` is sent as: no pool holds it.
    address internal constant UNKNOWN = address(0xBAD);
    string internal constant FULL = "test/fixtures/index-pool-sequences.json";

    struct Data {
        uint256 firstSequence;
        uint256[] tokens;
        uint256[] decimals;
        uint256[] weights;
        uint256[] fee;
        uint256[] start;
        uint256[] shares;
        uint256[] ops;
        uint256[] kind;
        uint256[] i;
        uint256[] o;
        uint256[] amount;
        uint256[] ok;
        uint256[] amountIn;
        uint256[] amountOut;
        uint256[] balances;
        uint256[] owed;
        uint256[] supply;
        uint256[] actor;
        uint256[] mask;
        uint256[] recipient;
        uint256[] paid;
        uint256[] unreleased;
        uint256[] held;
        uint256[] deferred;
        uint256[] reason;
        string[] reasons;
        uint256[] holdings;
    }

    /// The fresh-pool start attempts, from the full file.
    struct Starts {
        uint256[] tokens;
        uint256[] decimals;
        uint256[] weights;
        uint256[] amounts;
        uint256[] shares;
        uint256[] ok;
        uint256[] reason;
        string[] reasons;
    }

    /// Where a sequence's numbers begin in the flat columns.
    struct Cursor {
        uint256 token;
        uint256 op;
        uint256 view_;
    }

    /// The sequences in twenty parts, each under a test's gas, from the part files.
    function testTheSimulatorIsExactPart0() public {
        _replayRange(0);
    }

    function testTheSimulatorIsExactPart1() public {
        _replayRange(1);
    }

    function testTheSimulatorIsExactPart2() public {
        _replayRange(2);
    }

    function testTheSimulatorIsExactPart3() public {
        _replayRange(3);
    }

    function testTheSimulatorIsExactPart4() public {
        _replayRange(4);
    }

    function testTheSimulatorIsExactPart5() public {
        _replayRange(5);
    }

    function testTheSimulatorIsExactPart6() public {
        _replayRange(6);
    }

    function testTheSimulatorIsExactPart7() public {
        _replayRange(7);
    }

    function testTheSimulatorIsExactPart8() public {
        _replayRange(8);
    }

    function testTheSimulatorIsExactPart9() public {
        _replayRange(9);
    }

    function testTheSimulatorIsExactPart10() public {
        _replayRange(10);
    }

    function testTheSimulatorIsExactPart11() public {
        _replayRange(11);
    }

    function testTheSimulatorIsExactPart12() public {
        _replayRange(12);
    }

    function testTheSimulatorIsExactPart13() public {
        _replayRange(13);
    }

    function testTheSimulatorIsExactPart14() public {
        _replayRange(14);
    }

    function testTheSimulatorIsExactPart15() public {
        _replayRange(15);
    }

    function testTheSimulatorIsExactPart16() public {
        _replayRange(16);
    }

    function testTheSimulatorIsExactPart17() public {
        _replayRange(17);
    }

    function testTheSimulatorIsExactPart18() public {
        _replayRange(18);
    }

    function testTheSimulatorIsExactPart19() public {
        _replayRange(19);
    }

    function _replayRange(uint256 part) internal {
        Data memory data = _load(part);
        Cursor memory at;
        uint256 checked;
        uint256 expected;
        for (uint256 sequence; sequence < data.tokens.length; sequence++) {
            checked += _replay(data, sequence, at);
            expected += data.ops[sequence];
            at.token += data.tokens[sequence];
        }
        assertEq(checked, expected, "every op replayed");
        assertGt(checked, 0, "some ops");
    }

    /// The parts, in order, hold every sequence of the full file and no other.
    function testThePartsAreTheWholeFile() public view {
        string memory json = vm.readFile(FULL);
        uint256 total = vm.parseJsonUintArray(json, ".tokens").length;
        assertEq(vm.parseJsonUint(json, ".firstExtended"), 300, "300 sequences first");
        assertEq(vm.parseJsonUint(json, ".firstReasons"), 401, "then 101 extended");
        assertEq(vm.parseJsonUint(json, ".firstTransfers"), 402, "then one of reasons");
        uint256 next;
        for (uint256 part; part < PARTS; part++) {
            string memory piece = vm.readFile(_partPath(part));
            assertEq(vm.parseJsonUint(piece, ".firstSequence"), next, "in order");
            next += vm.parseJsonUintArray(piece, ".tokens").length;
        }
        assertEq(next, total, "every sequence");
    }

    function _partPath(uint256 part) internal pure returns (string memory) {
        return
            string.concat("test/fixtures/index-pool-sequences-part", vm.toString(part), ".json");
    }

    function _load(uint256 part) internal view returns (Data memory data) {
        string memory json = vm.readFile(_partPath(part));
        data.firstSequence = vm.parseJsonUint(json, ".firstSequence");
        data.tokens = vm.parseJsonUintArray(json, ".tokens");
        data.decimals = vm.parseJsonUintArray(json, ".decimals");
        data.weights = vm.parseJsonUintArray(json, ".weights");
        data.fee = vm.parseJsonUintArray(json, ".fee");
        data.start = vm.parseJsonUintArray(json, ".start");
        data.shares = vm.parseJsonUintArray(json, ".shares");
        data.ops = vm.parseJsonUintArray(json, ".ops");
        data.kind = vm.parseJsonUintArray(json, ".kind");
        data.i = vm.parseJsonUintArray(json, ".i");
        data.o = vm.parseJsonUintArray(json, ".o");
        data.amount = vm.parseJsonUintArray(json, ".amount");
        data.ok = vm.parseJsonUintArray(json, ".ok");
        data.amountIn = vm.parseJsonUintArray(json, ".amountIn");
        data.amountOut = vm.parseJsonUintArray(json, ".amountOut");
        data.balances = vm.parseJsonUintArray(json, ".balances");
        data.owed = vm.parseJsonUintArray(json, ".owed");
        data.supply = vm.parseJsonUintArray(json, ".supply");
        data.actor = vm.parseJsonUintArray(json, ".actor");
        data.mask = vm.parseJsonUintArray(json, ".mask");
        data.recipient = vm.parseJsonUintArray(json, ".recipient");
        data.paid = vm.parseJsonUintArray(json, ".paid");
        data.unreleased = vm.parseJsonUintArray(json, ".unreleased");
        data.held = vm.parseJsonUintArray(json, ".held");
        data.deferred = vm.parseJsonUintArray(json, ".deferred");
        data.reason = vm.parseJsonUintArray(json, ".reason");
        data.reasons = vm.parseJsonStringArray(json, ".reasons");
        data.holdings = vm.parseJsonUintArray(json, ".holdings");
    }

    function _replay(Data memory data, uint256 sequence, Cursor memory at)
        internal
        returns (uint256 checked)
    {
        vm.warp(START);
        uint256 seed = 0x10000 + (data.firstSequence + sequence) * 16;
        (IndexPool pool, address[] memory list) = _deploy(data, sequence, at.token, seed);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 k; k < list.length; k++) {
            amounts[k] = data.start[at.token + k];
        }
        pool.start(amounts, data.shares[sequence], type(uint256).max);
        for (uint256 step; step < data.ops[sequence]; step++) {
            assertEq(data.ok[at.op] == 1, data.reason[at.op] == 0, "refused for a reason");
            uint256 free = _freeMemory();
            _op(pool, list, data, at.op);
            _assertViews(pool, list, data, at);
            // Nothing an op allocates outlives it, so its memory is reused: a part's
            // thousand ops would otherwise run past a test's memory gas.
            _setFreeMemory(free);
            at.op++;
            checked++;
        }
    }

    /// Tokens at ascending addresses from `seed`, so the pool's order is the fixture's, and
    /// the pool, not yet started.
    function _deploy(Data memory data, uint256 sequence, uint256 first, uint256 seed)
        internal
        returns (IndexPool pool, address[] memory list)
    {
        uint256 count = data.tokens[sequence];
        list = new address[](count);
        uint256[] memory weights = new uint256[](count);
        for (uint256 k; k < count; k++) {
            list[k] = address(uint160(seed + k));
            deployCodeTo(
                "IndexWorld.sol:IndexToken",
                abi.encode(uint8(data.decimals[first + k])),
                list[k]
            );
            for (uint256 a; a < ACTORS; a++) {
                IndexToken(list[k]).mint(_actor(a), 1e60);
            }
            weights[k] = data.weights[first + k];
        }
        pool = new IndexPool(
            "Index",
            "IDX",
            list,
            weights,
            data.fee[sequence],
            address(0xFEE),
            address(0),
            0,
            false,
            address(this)
        );
        for (uint256 k; k < count; k++) {
            for (uint256 a; a < ACTORS; a++) {
                vm.prank(_actor(a));
                IndexToken(list[k]).approve(address(pool), type(uint256).max);
            }
        }
    }

    /// Runs one op. One the simulator refused must revert with the error it recorded; any
    /// other must go through and return what the simulator computed.
    function _op(IndexPool pool, address[] memory list, Data memory data, uint256 at) internal {
        if (data.kind[at] == WARP) {
            vm.warp(block.timestamp + data.amount[at]);
            return;
        }
        bytes memory call = _calldata(pool, list, data, at);
        uint256 reason = data.reason[at];
        vm.startPrank(_actor(data.actor[at]));
        // Nothing may come between the expectation and the call it is about.
        if (reason != 0) vm.expectRevert(_reasonData(data.reasons, reason));
        (bool done, bytes memory returned) = address(pool).call(call);
        vm.stopPrank();
        if (!done) fail(string.concat("op ", vm.toString(at), ": ", vm.toString(returned)));
        if (reason == 0) _assertReturned(data, at, returned);
    }

    function _calldata(IndexPool pool, address[] memory list, Data memory data, uint256 at)
        internal
        view
        returns (bytes memory)
    {
        uint256 kind = data.kind[at];
        uint256 amount = data.amount[at];
        address token = _token(list, data.i[at]);
        uint256 most = type(uint256).max;
        if (kind <= SWAP_OUT) {
            bool exactIn = kind == SWAP_IN;
            return abi.encodeCall(
                IndexPool.swap,
                (
                    token,
                    _token(list, data.o[at]),
                    amount,
                    exactIn,
                    exactIn ? 0 : most,
                    address(this),
                    most
                )
            );
        }
        if (kind == JOIN) {
            return abi.encodeCall(IndexPool.join, (amount, _maxes(list.length), most));
        }
        if (kind == DONATE) return abi.encodeCall(IndexPool.donate, (token, amount));
        if (kind == PAY_PROTOCOL) return abi.encodeCall(IndexPool.payProtocol, (token));
        if (kind == START_AGAIN) {
            return abi.encodeCall(IndexPool.start, (new uint256[](list.length), amount, most));
        }
        if (kind == TRANSFER) {
            return abi.encodeCall(ERC20.transfer, (_actor(data.recipient[at]), amount));
        }
        if (kind == CLAIM) {
            uint256 code = data.recipient[at];
            if (code == SELF) return abi.encodeWithSignature("claim(address)", token);
            address recipient = _recipient(pool, code);
            return abi.encodeWithSignature("claim(address,address)", token, recipient);
        }
        // An exit, deferring the tokens in `mask` (none for a plain exit).
        address[] memory deferring = _deferring(list, data.mask[at]);
        return
            abi.encodeCall(
                IndexPool.exit, (amount, new uint256[](list.length), deferring, most)
            );
    }

    /// What a swap, claim or protocol payment returned must be the simulator's.
    function _assertReturned(Data memory data, uint256 at, bytes memory returned)
        internal
        pure
    {
        uint256 kind = data.kind[at];
        if (kind <= SWAP_OUT) {
            (uint256 amountIn, uint256 amountOut) = abi.decode(returned, (uint256, uint256));
            assertEq(amountIn, data.amountIn[at], "amount in");
            assertEq(amountOut, data.amountOut[at], "amount out");
        }
        if (kind == CLAIM) assertEq(abi.decode(returned, (uint256)), data.paid[at], "claimed");
        if (kind == PAY_PROTOCOL) {
            assertEq(abi.decode(returned, (uint256)), data.paid[at], "protocol paid");
        }
    }

    /// The revert data of a `reasons` entry: Solidity's arithmetic panic, or a custom error
    /// without arguments, whose data is its selector alone.
    function _reasonData(string[] memory names, uint256 code)
        internal
        pure
        returns (bytes memory)
    {
        string memory name = names[code];
        if (keccak256(bytes(name)) == keccak256("Panic(0x11)")) {
            return stdError.arithmeticError;
        }
        return abi.encodeWithSelector(bytes4(keccak256(bytes(string.concat(name, "()")))));
    }

    /// The fixture's names are the contracts' own errors, in the order the codes use.
    function testTheReasonsNameTheContractsErrors() public view {
        string[] memory names = vm.parseJsonStringArray(vm.readFile(FULL), ".reasons");
        bytes4[REASON_COUNT] memory errors = [
            bytes4(0),
            IndexPool.TradeTooSmall.selector,
            IndexMath.MaxInRatio.selector,
            IndexMath.MaxOutRatio.selector,
            IndexPool.BalanceTooLow.selector,
            IndexPool.OutflowLimit.selector,
            IndexPool.BalanceTooHigh.selector,
            IndexPool.ZeroAmount.selector,
            IndexPool.InvalidRecipient.selector,
            IndexPool.AlreadyStarted.selector,
            IndexPool.StartTooSmall.selector,
            IndexPool.InvalidShares.selector,
            ERC20.InsufficientBalance.selector,
            IndexPool.SameToken.selector,
            bytes4(0),
            FixedPointMathLib.MulWadFailed.selector,
            FixedPointMathLib.FullMulDivFailed.selector,
            ERC20.TotalSupplyOverflow.selector,
            FixedPointMathLib.LnWadUndefined.selector,
            FixedPointMathLib.ExpOverflow.selector,
            IndexPool.NotCreator.selector,
            IndexPool.UnknownToken.selector,
            IndexPool.NotStarted.selector
        ];
        assertEq(names.length, REASON_COUNT, "every code named");
        assertEq(names[0], "", "code 0 is an accepted op");
        assertEq(_reasonData(names, 14), stdError.arithmeticError, "the arithmetic panic");
        for (uint256 code = 1; code < REASON_COUNT; code++) {
            if (code == 14) continue;
            assertEq(
                _reasonData(names, code), abi.encodeWithSelector(errors[code]), names[code]
            );
        }
    }

    /// Index `n` of an `n`-token pool is a token the pool does not hold.
    function _token(address[] memory list, uint256 index) internal pure returns (address) {
        if (index < list.length) return list[index];
        return UNKNOWN;
    }

    /// Calls on pools never started, from `unstarted`: each must revert as recorded.
    function testUnstartedPoolsRefuseAsSimulated() public {
        Data memory data = _loadUnstarted();
        uint256 first;
        uint256 at;
        for (uint256 pool; pool < data.tokens.length; pool++) {
            (IndexPool unstarted, address[] memory list) =
                _deploy(data, pool, first, 0x60000 + pool * 16);
            first += list.length;
            for (uint256 step; step < data.ops[pool]; step++) {
                assertEq(data.ok[at] == 1, data.reason[at] == 0, "refused for a reason");
                _op(unstarted, list, data, at);
                assertFalse(unstarted.started(), "still not started");
                at++;
            }
        }
        assertEq(at, data.kind.length, "every call replayed");
        assertGt(at, 0, "some calls");
    }

    function _loadUnstarted() internal view returns (Data memory data) {
        string memory json = vm.readFile(FULL);
        data.tokens = vm.parseJsonUintArray(json, ".unstarted.tokens");
        data.decimals = vm.parseJsonUintArray(json, ".unstarted.decimals");
        data.weights = vm.parseJsonUintArray(json, ".unstarted.weights");
        data.fee = vm.parseJsonUintArray(json, ".unstarted.fee");
        data.ops = vm.parseJsonUintArray(json, ".unstarted.ops");
        data.kind = vm.parseJsonUintArray(json, ".unstarted.kind");
        data.i = vm.parseJsonUintArray(json, ".unstarted.i");
        data.o = vm.parseJsonUintArray(json, ".unstarted.o");
        data.amount = vm.parseJsonUintArray(json, ".unstarted.amount");
        data.actor = vm.parseJsonUintArray(json, ".unstarted.actor");
        data.mask = vm.parseJsonUintArray(json, ".unstarted.mask");
        data.recipient = vm.parseJsonUintArray(json, ".unstarted.recipient");
        data.ok = vm.parseJsonUintArray(json, ".unstarted.ok");
        data.reason = vm.parseJsonUintArray(json, ".unstarted.reason");
        data.reasons = vm.parseJsonStringArray(json, ".reasons");
    }

    function _recipient(IndexPool pool, uint256 code) internal view returns (address) {
        if (code < ACTORS) return _actor(code);
        if (code == ZERO_RECIPIENT) return address(0);
        return address(pool);
    }

    function _deferring(address[] memory list, uint256 mask)
        internal
        pure
        returns (address[] memory deferring)
    {
        // Up to bit `n`, the token the pool does not hold.
        uint256 count;
        for (uint256 k; k <= list.length; k++) {
            if (mask >> k & 1 == 1) count++;
        }
        deferring = new address[](count);
        count = 0;
        for (uint256 k; k <= list.length; k++) {
            if (mask >> k & 1 == 0) continue;
            deferring[count] = _token(list, k);
            count++;
        }
    }

    /// Actor 0 is this test, the creator; the others hold no shares until they join.
    function _actor(uint256 index) internal view returns (address) {
        if (index == 0) return address(this);
        return address(uint160(0xA0000 + index));
    }

    function _assertViews(
        IndexPool pool,
        address[] memory list,
        Data memory data,
        Cursor memory at
    ) internal view {
        uint256[] memory held = pool.balances();
        for (uint256 k; k < list.length; k++) {
            assertEq(
                held[k],
                data.balances[at.view_ + k],
                string.concat("balance at op ", vm.toString(at.op))
            );
            assertEq(pool.owed(list[k]), data.owed[at.view_ + k], "protocol's cut");
            assertEq(pool.unreleased(list[k]), data.unreleased[at.view_ + k], "unreleased");
            assertEq(
                IndexToken(list[k]).balanceOf(address(pool)),
                data.held[at.view_ + k],
                "held: stored, unreleased, owed and deferred"
            );
            for (uint256 a; a < ACTORS; a++) {
                assertEq(
                    pool.deferred(_actor(a), list[k]),
                    data.deferred[at.view_ * ACTORS + a * list.length + k],
                    "deferred"
                );
            }
        }
        assertEq(pool.totalSupply(), data.supply[at.op], "supply");
        for (uint256 a; a < ACTORS; a++) {
            assertEq(pool.balanceOf(_actor(a)), data.holdings[at.op * ACTORS + a], "shares");
        }
        at.view_ += list.length;
    }

    /// Starts the simulator refused (too small an amount, too few or too many shares, the
    /// growth-index floor, an amount past the cap) revert with the error it recorded; the
    /// ones it took go through.
    function testStartsAreRefusedAsSimulated() public {
        Starts memory s = _loadStarts();
        uint256 first;
        for (uint256 attempt; attempt < s.tokens.length; attempt++) {
            uint256 count = s.tokens[attempt];
            address[] memory list = new address[](count);
            uint256[] memory poolWeights = new uint256[](count);
            uint256[] memory poolAmounts = new uint256[](count);
            for (uint256 k; k < count; k++) {
                list[k] = address(uint160(0x50000 + attempt * 16 + k));
                deployCodeTo(
                    "IndexWorld.sol:IndexToken",
                    abi.encode(uint8(s.decimals[first + k])),
                    list[k]
                );
                IndexToken(list[k]).mint(address(this), type(uint256).max);
                poolWeights[k] = s.weights[first + k];
                poolAmounts[k] = s.amounts[first + k];
            }
            first += count;
            uint256 reason = s.reason[attempt];
            assertEq(s.ok[attempt] == 1, reason == 0, "refused for a reason");
            bytes memory expected = reason == 0 ? bytes("") : _reasonData(s.reasons, reason);
            _tryStart(list, poolWeights, poolAmounts, s.shares[attempt], expected);
        }
    }

    function _loadStarts() internal view returns (Starts memory s) {
        string memory json = vm.readFile(FULL);
        s.tokens = vm.parseJsonUintArray(json, ".starts.tokens");
        s.decimals = vm.parseJsonUintArray(json, ".starts.decimals");
        s.weights = vm.parseJsonUintArray(json, ".starts.weights");
        s.amounts = vm.parseJsonUintArray(json, ".starts.amounts");
        s.shares = vm.parseJsonUintArray(json, ".starts.shares");
        s.ok = vm.parseJsonUintArray(json, ".starts.ok");
        s.reason = vm.parseJsonUintArray(json, ".starts.reason");
        s.reasons = vm.parseJsonStringArray(json, ".reasons");
    }

    /// `expected` is the revert data of a refused start, empty for one that goes through.
    function _tryStart(
        address[] memory list,
        uint256[] memory weights,
        uint256[] memory amounts,
        uint256 shares,
        bytes memory expected
    ) internal {
        IndexPool pool = new IndexPool(
            "Index",
            "IDX",
            list,
            weights,
            3e15,
            address(0xFEE),
            address(0),
            0,
            false,
            address(this)
        );
        for (uint256 k; k < list.length; k++) {
            IndexToken(list[k]).approve(address(pool), type(uint256).max);
        }
        bytes memory call =
            abi.encodeCall(IndexPool.start, (amounts, shares, type(uint256).max));
        // Nothing may come between the expectation and the call it is about.
        if (expected.length != 0) vm.expectRevert(expected);
        (bool done, bytes memory returned) = address(pool).call(call);
        if (!done) fail(string.concat("start: ", vm.toString(returned)));
    }

    function _freeMemory() internal pure returns (uint256 free) {
        assembly ("memory-safe") {
            free := mload(0x40)
        }
    }

    function _setFreeMemory(uint256 free) internal pure {
        assembly ("memory-safe") {
            mstore(0x40, free)
        }
    }

    function _maxes(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 k; k < count; k++) {
            list[k] = type(uint256).max;
        }
    }
}
