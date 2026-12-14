// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../../src/index/pools/IndexShare.sol";
import { IndexToken } from "../utils/IndexWorld.sol";
import { IIndexPools } from "../utils/IndexPoolsWorld.sol";
import { IndexPoolsNestedWorld } from "../utils/IndexPoolsNestedWorld.sol";

/// Vouches for whatever the test says.
contract SecondAdapter {
    mapping(address => bool) public vouched;

    function setVouched(address venue) external {
        vouched[venue] = true;
    }

    function isVenue(address venue) external view returns (bool) {
        return vouched[venue];
    }
}

/// Second review of the three uncommitted gas changes (A started-flag-first, B lazy outflow
/// level, C `_takeEarned`). One world, two codes: every action runs on the working-tree
/// singleton, is rolled back, runs again with the HEAD singleton's runtime etched in its
/// place (`test/audit/head/*`, renamed compile-only copies), and is rolled back and replayed
/// on the working tree. Success, return or revert data, every log, and the final value of
/// every storage slot either run wrote (any account) must match.
contract AuditCoreSecondTest is IndexPoolsNestedWorld {
    struct Run {
        bool ok;
        bytes ret;
        bytes32 logs;
        address[] accounts;
        bytes32[] slots;
    }

    bytes internal headCode;
    bytes32 internal newHash;
    SecondAdapter internal adapter;
    address[] internal actors;
    address[] internal list3;
    address[] internal shareTokens;
    uint256[] internal idTable;
    uint256[] internal liveIds;
    address internal x;
    address internal y;
    uint256 internal calls;
    uint256 internal passed;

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
        actors.push(carol);
        adapter = new SecondAdapter();
        // A venue must hold code; carol stays prankable.
        vm.etch(carol, hex"00");
        adapter.setVouched(carol);
        pools.setAdapter(address(adapter), true);
        pools.registerVenue(carol, address(adapter));
        vm.roll(block.number + 1);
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

    /// The values now held in every slot either run wrote.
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

    /// Keeps the random runs honest: a good share of the calls must succeed.
    function _report() internal {
        emit log_named_uint("calls", calls);
        emit log_named_uint("succeeded", passed);
        assertGt(passed * 4, calls, "mostly reverting");
    }

    function _swapData(IndexPools.Step[] memory steps) internal view returns (bytes memory) {
        return abi.encodeCall(IIndexPools.swap, (steps, address(this), FAR));
    }

    function _selector(bytes memory ret) internal pure returns (bytes4 sel) {
        assembly ("memory-safe") {
            sel := mload(add(ret, 0x20))
        }
    }

    // ------------------------------------------------------------- worlds

    function _fundActors(address[] memory list) internal {
        for (uint256 a; a < actors.length; a++) {
            for (uint256 i; i < list.length; i++) {
                if (pools.idOf(list[i]) == 0) IndexToken(list[i]).mint(actors[a], 1e30);
                vm.prank(actors[a]);
                ERC20(list[i]).approve(address(pools), type(uint256).max);
            }
        }
    }

    function _spreadShares(uint256 id) internal {
        IndexShare share = _share(id);
        uint256 each = share.balanceOf(address(this)) / 5;
        share.transfer(alice, each);
        share.transfer(bob, each);
        share.transfer(carol, each);
    }

    /// Pool 1 [a,b,c] 30/30/40, pool 2 [a,b] 50/50 at 1% fee, pool 3 [b,c] created only.
    function _plainWorld() internal {
        list3 = _tokens(_same(18, 3));
        uint256[] memory w = _weights3();
        uint256 one = _create(list3, w, FEE, address(0), 0);
        _start(one, _units3(1000, 1000, 2000), 1e24);
        address[] memory two = _pairSorted(list3[0], list3[1]);
        uint256 second = _create(two, _equal(2), 1e16, address(0), 0);
        _start(second, _units(500, 500), 1e24);
        _create(_pairSorted(list3[1], list3[2]), _equal(2), FEE, address(0), 0);
        _fundActors(list3);
        _spreadShares(one);
        _spreadShares(second);
        shareTokens.push(pools.pool(one).share);
        shareTokens.push(pools.pool(second).share);
        liveIds.push(one);
        liveIds.push(second);
        uint256[8] memory table = [uint256(1), 1, 1, 2, 2, 3, 0, 4];
        for (uint256 i; i < 8; i++) {
            idTable.push(table[i]);
        }
    }

    /// Inner B [x,y], outer A [S_B, x]: the outer and inner pools share the plain token x.
    function _sharedWorld() internal returns (uint256 idB, uint256 idA) {
        address[] memory xy = _tokens(_same(18, 2));
        x = xy[0];
        y = xy[1];
        idB = _poolWithTokens(xy, _equal(2), _units(1000, 1000), FEE);
        address shareB = pools.pool(idB).share;
        address[] memory listA = _pairSorted(shareB, x);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        uint256[] memory amounts = new uint256[](2);
        amounts[_indexOf(listA, shareB)] = 3e23;
        amounts[_indexOf(listA, x)] = 600e18;
        pools.start(idA, amounts, 1e24, FAR);
        list3.push(x);
        list3.push(y);
        list3.push(shareB);
        _fundActors(list3);
        _fundActors(_pairSorted(shareB, pools.pool(idA).share));
        _spreadShares(idB);
        _spreadShares(idA);
        shareTokens.push(shareB);
        shareTokens.push(pools.pool(idA).share);
        liveIds.push(idB);
        liveIds.push(idA);
        uint256[8] memory table = [idB, idB, idA, idA, idA, idB, 0, 9];
        for (uint256 i; i < 8; i++) {
            idTable.push(table[i]);
        }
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

    // ------------------------------------------------------------- random actions

    function _act(uint256 seed) internal {
        uint256 kind = seed % 12;
        seed >>= 8;
        if (kind < 4) {
            _actSwap(seed);
        } else if (kind == 4) {
            vm.warp(block.timestamp + seed % 30 hours);
        } else if (kind == 5) {
            _actJoin(seed);
        } else if (kind == 6) {
            _actExit(seed);
        } else if (kind == 7) {
            _actDonate(seed);
        } else if (kind == 8) {
            _actCollect(seed);
        } else if (kind == 9) {
            _actMove(seed);
        } else if (kind == 10) {
            _actVenue(seed);
        } else {
            _actPay(seed);
        }
    }

    function _actPay(uint256 seed) internal {
        bytes memory pay = abi.encodeCall(IIndexPools.payProtocol, (_tok(seed)));
        _diff(address(this), address(pools), pay);
        bytes memory claim = abi.encodeWithSignature("claim(address)", _tok(seed >> 8));
        _diff(actors[(seed >> 16) % actors.length], address(pools), claim);
    }

    function _tok(uint256 seed) internal view returns (address) {
        return list3[seed % list3.length];
    }

    function _known(uint256 id) internal view returns (bool) {
        if (id == 0) return false;
        return id <= pools.poolCount();
    }

    function _started(uint256 id) internal view returns (bool) {
        if (!_known(id)) return false;
        return pools.pool(id).started;
    }

    function _tokensOf(uint256 id) internal view returns (address[] memory) {
        if (_known(id)) return pools.tokens(id);
        return pools.tokens(liveIds[0]);
    }

    function _randStep(uint256 seed, address prevOut)
        internal
        view
        returns (IndexPools.Step memory step)
    {
        step.id = idTable[seed % idTable.length];
        address[] memory list = _tokensOf(step.id);
        uint256 i = (seed >> 3) % list.length;
        uint256 j = (i + 1 + (seed >> 6) % (list.length - 1)) % list.length;
        step.exactIn = (seed >> 9) & 1 == 0;
        uint256 bal = 1e18;
        if (_started(step.id)) bal = pools.balances(step.id)[step.exactIn ? i : j];
        step.amount = bal * (1 + (seed >> 10) % 34) / 100 + 1;
        step.tokenIn = list[i];
        step.tokenOut = list[j];
        if ((seed >> 20) % 4 == 0) {
            if (prevOut != address(0)) {
                step.tokenIn = prevOut;
                step.amount = CHAIN_AMOUNT;
                step.exactIn = true;
            }
        }
        step.limit = step.exactIn ? 0 : FAR;
    }

    uint256 internal constant CHAIN_AMOUNT = type(uint256).max;

    function _actSwap(uint256 seed) internal {
        uint256 n = 1 + seed % 4;
        IndexPools.Step[] memory steps = new IndexPools.Step[](n);
        address prevOut;
        for (uint256 i; i < n; i++) {
            steps[i] = _randStep(uint256(keccak256(abi.encode(seed, i))), prevOut);
            prevOut = steps[i].tokenOut;
        }
        IndexPools.Step memory s = steps[0];
        bytes memory quote = abi.encodeCall(
            IIndexPools.quoteSwap, (s.id, s.tokenIn, s.tokenOut, s.amount, s.exactIn)
        );
        (bool quoted, bytes memory q) = _diff(address(this), address(pools), quote);
        (bool ok, bytes memory ret) = _diff(address(this), address(pools), _swapData(steps));
        if (n != 1) return;
        // A quote and a one-step swap at the same state agree on success and amounts, except
        // that the swapper can run out of a share token it pays in.
        if (quoted) {
            if (!ok) {
                assertEq(_selector(ret), bytes4(0xf4d678b8), "quote passed, swap failed");
                return;
            }
        }
        assertEq(quoted, ok, "quote vs swap success");
        if (!ok) return;
        (uint256 qIn, uint256 qOut) = abi.decode(q, (uint256, uint256));
        (uint256[] memory ins, uint256[] memory outs) = abi.decode(ret, (uint256[], uint256[]));
        assertEq(qIn, ins[0], "quote in");
        assertEq(qOut, outs[0], "quote out");
    }

    function _deadline(uint256 seed) internal view returns (uint256) {
        if (seed % 7 == 0) return block.timestamp - 1;
        return FAR;
    }

    function _actJoin(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = idTable[(seed >> 4) % idTable.length];
        uint256 supply = 1e24;
        if (_started(id)) supply = pools.totalSupply(id);
        uint256 shares = supply * ((seed >> 8) % 20) / 100;
        uint256 count = _tokensOf(id).length;
        bytes memory data = abi.encodeCall(
            IIndexPools.join, (id, shares, _maxes(count), _deadline(seed >> 16))
        );
        _diff(who, address(pools), data);
    }

    function _actExit(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = idTable[(seed >> 4) % idTable.length];
        address[] memory list = _tokensOf(id);
        uint256 held;
        if (_known(id)) held = _share(id).balanceOf(who);
        uint256 shares = held * ((seed >> 8) % 101) / 100;
        address[] memory deferring = new address[](list.length);
        uint256 n;
        for (uint256 i; i < list.length; i++) {
            if ((seed >> (16 + i)) & 1 == 0) continue;
            deferring[n] = list[i];
            n++;
        }
        assembly ("memory-safe") {
            mstore(deferring, n)
        }
        bytes memory data = abi.encodeCall(
            IIndexPools.exit,
            (id, shares, _zeros(list.length), deferring, _deadline(seed >> 24))
        );
        _diff(who, address(pools), data);
    }

    function _actDonate(uint256 seed) internal {
        uint256 id = idTable[seed % idTable.length];
        uint256 amount = 1e15 * (1 + (seed >> 12) % 1_000_000);
        bytes memory data = abi.encodeCall(IIndexPools.donate, (id, _tok(seed >> 8), amount));
        _diff(address(this), address(pools), data);
    }

    /// A token list of one to four entries, duplicates allowed.
    function _list(uint256 seed) internal view returns (address[] memory list) {
        list = new address[](1 + seed % 4);
        for (uint256 i; i < list.length; i++) {
            list[i] = _tok(seed >> (4 + 4 * i));
        }
    }

    function _actCollect(uint256 seed) internal {
        address who = actors[seed % actors.length];
        uint256 id = idTable[(seed >> 4) % idTable.length];
        bytes memory data = abi.encodeCall(IIndexPools.collect, (id, _list(seed >> 8)));
        _diff(who, address(pools), data);
    }

    function _actVenue(uint256 seed) internal {
        uint256 id = idTable[(seed >> 4) % idTable.length];
        address[] memory list = _list(seed >> 8);
        uint256 kind = seed % 4;
        if (kind == 0) {
            bytes memory data = abi.encodeCall(IIndexPools.collectFor, (id, carol, list));
            _diff(address(adapter), address(pools), data);
            return;
        }
        if (kind == 1) {
            bytes memory data = abi.encodeCall(IIndexPools.toProtocol, (id, carol, list));
            _diff(bob, address(pools), data);
            return;
        }
        bool approved = kind == 2;
        bytes memory set = abi.encodeCall(IIndexPools.setAdapter, (address(adapter), approved));
        _diff(address(this), address(pools), set);
    }

    function _actMove(uint256 seed) internal {
        address from = actors[seed % actors.length];
        address to = actors[(seed >> 4) % actors.length];
        address share = shareTokens[(seed >> 8) % shareTokens.length];
        uint256 amount = ERC20(share).balanceOf(from) * ((seed >> 12) % 101) / 100;
        _diff(from, share, abi.encodeCall(ERC20.transfer, (to, amount)));
    }

    // ------------------------------------------------------------- differential tests

    function testFuzz_differentialPlain(uint256 seed) public {
        _plainWorld();
        for (uint256 i; i < 40; i++) {
            _act(uint256(keccak256(abi.encode(seed, i))));
        }
        _report();
    }

    /// The shared-token nested world, differential and solvent after every action.
    function testFuzz_differentialSharedNested(uint256 seed) public {
        (uint256 idB, uint256 idA) = _sharedWorld();
        for (uint256 i; i < 40; i++) {
            _act(uint256(keccak256(abi.encode(seed, i))));
            _solvent(idB, idA);
        }
        _report();
        _drain(idB, idA);
    }

    // ------------------------------------------------------------- shared-token solvency

    function _holders() internal view returns (address[] memory h) {
        h = new address[](actors.length + 2);
        for (uint256 i; i < actors.length; i++) {
            h[i] = actors[i];
        }
        h[actors.length] = pools.DEAD();
        h[actors.length + 1] = protocol;
    }

    function _solvent(uint256 idB, uint256 idA) internal view {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idB;
        ids[1] = idA;
        address[] memory h = _holders();
        for (uint256 i; i < list3.length; i++) {
            _assertSolvent(list3[i], ids, h);
        }
    }

    /// Everyone takes everything out: every collect, exit and claim must pay in full.
    function _drain(uint256 idB, uint256 idA) internal {
        vm.warp(block.timestamp + 3 days);
        pools.setAdapter(address(adapter), true);
        address[] memory feesA = nested.feeTokens(idA);
        address[] memory feesB = nested.feeTokens(idB);
        vm.prank(address(adapter));
        pools.collectFor(idA, carol, feesA);
        vm.prank(address(adapter));
        pools.collectFor(idB, carol, feesB);
        for (uint256 a; a < actors.length; a++) {
            address who = actors[a];
            if (who == carol) continue;
            vm.startPrank(who);
            pools.collect(idA, feesA);
            pools.collect(idB, feesB);
            _exitAll(idA, who);
            _exitAll(idB, who);
            for (uint256 i; i < list3.length; i++) {
                pools.claim(list3[i]);
            }
            vm.stopPrank();
        }
        for (uint256 i; i < list3.length; i++) {
            pools.payProtocol(list3[i]);
        }
        _solvent(idB, idA);
        emit log_named_uint(
            "x slack", ERC20(x).balanceOf(address(pools)) - _booked(x, idB, idA)
        );
    }

    function _exitAll(uint256 id, address who) internal {
        uint256 held = _share(id).balanceOf(who);
        if (held == 0) return;
        uint256 count = pools.tokens(id).length;
        pools.exit(id, held, _zeros(count), new address[](0), FAR);
    }

    function _booked(address token, uint256 idB, uint256 idA)
        internal
        view
        returns (uint256 booked)
    {
        uint256[2] memory ids = [idB, idA];
        address[] memory h = _holders();
        booked = pools.owed(token);
        for (uint256 k; k < h.length; k++) {
            booked += pools.deferred(h[k], token);
        }
        for (uint256 j; j < 2; j++) {
            address[] memory own = pools.tokens(ids[j]);
            uint256[] memory bals = pools.balances(ids[j]);
            for (uint256 i; i < own.length; i++) {
                if (own[i] != token) continue;
                booked += bals[i] + pools.unreleased(ids[j], token);
            }
            address[] memory fees = nested.feeTokens(ids[j]);
            for (uint256 i; i < fees.length; i++) {
                if (fees[i] != token) continue;
                for (uint256 k; k < h.length; k++) {
                    booked += pools.earned(ids[j], h[k])[i];
                }
            }
        }
    }

    // ------------------------------------------------------------- directed: B

    function _outStep(uint256 id, address tokenIn, address tokenOut, uint256 amount)
        internal
        pure
        returns (IndexPools.Step memory)
    {
        return IndexPools.Step({
            id: id,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amount: amount,
            exactIn: false,
            limit: FAR
        });
    }

    /// Pool 2 [a,b]: in one window `b` falls to about 75% of its level, in the next it is
    /// pushed back up; returns `b`'s balance once `gapWindows` more windows have passed.
    function _lowThenHigh(uint256 gapWindows) internal returns (uint256 id, uint256 bBalance) {
        _plainWorld();
        id = 2;
        address a = list3[0];
        address b = list3[1];
        for (uint256 i; i < 2; i++) {
            uint256 bal = pools.balances(id)[1];
            _swapOne(_outStep(id, a, b, bal * 13 / 100));
        }
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 2; i++) {
            uint256 bal = pools.balances(id)[1];
            _swapOne(IndexPools.Step(id, b, a, bal * 25 / 100, true, 0));
        }
        vm.warp(block.timestamp + gapWindows * 1 days);
        bBalance = pools.balances(id)[1];
    }

    function _swapOne(IndexPools.Step memory step) internal {
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = step;
        (bool ok,) = _diff(address(this), address(pools), _swapData(steps));
        assertTrue(ok, "setup swap");
    }

    /// Same pool, two steps: step one writes this window's level, step two takes the lazy
    /// path, falls below 70% of the current level and passes only on the previous level.
    function test_lazyPathPassesOnPreviousLevel() public {
        (uint256 id, uint256 high) = _lowThenHigh(1);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _outStep(id, list3[0], list3[1], high * 22 / 100);
        uint256 low = high - high * 22 / 100;
        steps[1] = _outStep(id, list3[0], list3[1], low * 22 / 100);
        uint256 finalB = low - low * 22 / 100;
        assertLt(finalB * 100, high * 70, "below the current level's floor");
        (bool ok, bytes memory ret) = _diff(address(this), address(pools), _swapData(steps));
        assertTrue(ok, string(ret));
    }

    /// The same two steps two windows later: no previous level, so the lazy path reverts.
    function test_lazyPathNoPreviousLevelReverts() public {
        (uint256 id, uint256 high) = _lowThenHigh(2);
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _outStep(id, list3[0], list3[1], high * 22 / 100);
        uint256 low = high - high * 22 / 100;
        steps[1] = _outStep(id, list3[0], list3[1], low * 22 / 100);
        (bool ok, bytes memory ret) = _diff(address(this), address(pools), _swapData(steps));
        assertFalse(ok);
        assertEq(_selector(ret), IndexPoolsState.OutflowLimit.selector);
    }

    /// Both levels fail: four steps of 25% on the lazy path.
    function test_lazyPathBothLevelsFail() public {
        (uint256 id, uint256 bal) = _lowThenHigh(1);
        IndexPools.Step[] memory steps = new IndexPools.Step[](4);
        for (uint256 i; i < 4; i++) {
            steps[i] = _outStep(id, list3[0], list3[1], bal * 22 / 100);
            bal -= bal * 22 / 100;
        }
        (bool ok, bytes memory ret) = _diff(address(this), address(pools), _swapData(steps));
        assertFalse(ok);
        assertEq(_selector(ret), IndexPoolsState.OutflowLimit.selector);
    }

    /// A join and an exit between the level and a later single-step swap in the same window
    /// (the lazy path at a different supply).
    function test_lazyPathAfterSupplyChange() public {
        (uint256 id, uint256 high) = _lowThenHigh(1);
        _swapOne(_outStep(id, list3[0], list3[1], high * 20 / 100));
        uint256 supply = pools.totalSupply(id);
        bytes memory join = abi.encodeCall(IIndexPools.join, (id, supply / 2, _maxes(2), FAR));
        (bool joined,) = _diff(alice, address(pools), join);
        assertTrue(joined);
        uint256 bal = pools.balances(id)[1];
        IndexPools.Step[] memory steps = new IndexPools.Step[](2);
        steps[0] = _outStep(id, list3[0], list3[1], bal * 22 / 100);
        steps[1] = IndexPools.Step(id, list3[1], list3[0], CHAIN_AMOUNT, true, 0);
        _diff(address(this), address(pools), _swapData(steps));
        uint256 held = _share(id).balanceOf(bob);
        bytes memory out =
            abi.encodeCall(IIndexPools.exit, (id, held, _zeros(2), new address[](0), FAR));
        _diff(bob, address(pools), out);
        bal = pools.balances(id)[1];
        _diff(address(this), address(pools), _swapData(_single(id, bal * 29 / 100)));
    }

    function _single(uint256 id, uint256 amount)
        internal
        view
        returns (IndexPools.Step[] memory steps)
    {
        steps = new IndexPools.Step[](1);
        steps[0] = _outStep(id, list3[0], list3[1], amount);
    }

    // ------------------------------------------------------------- directed: A

    function test_startedCheckOrderEveryCaller() public {
        _plainWorld();
        uint256[5] memory ids = [uint256(0), 1, 3, 4, type(uint256).max];
        for (uint256 k; k < 5; k++) {
            uint256 id = ids[k];
            _diff(address(this), address(pools), _swapData(_single(id, 1e18)));
            bytes memory q =
                abi.encodeCall(IIndexPools.quoteSwap, (id, list3[0], list3[1], 1e18, false));
            _diff(address(this), address(pools), q);
            _diff(alice, address(pools), abi.encodeCall(IIndexPools.collect, (id, list3)));
            _diff(
                address(this),
                address(pools),
                abi.encodeCall(IIndexPools.donate, (id, list3[1], 1e18))
            );
            _diff(
                bob, address(pools), abi.encodeCall(IIndexPools.toProtocol, (id, carol, list3))
            );
            bytes memory cf = abi.encodeCall(IIndexPools.collectFor, (id, carol, list3));
            _diff(address(adapter), address(pools), cf);
            for (uint256 d; d < 2; d++) {
                uint256 deadline = d == 0 ? FAR : block.timestamp - 1;
                _diff(
                    alice,
                    address(pools),
                    abi.encodeCall(IIndexPools.join, (id, 1e18, _maxes(2), deadline))
                );
                bytes memory ex = abi.encodeCall(
                    IIndexPools.exit, (id, 1e18, _zeros(2), new address[](0), deadline)
                );
                _diff(alice, address(pools), ex);
            }
        }
    }

    // ------------------------------------------------------------- directed: C

    /// Duplicates, a zero-share holder with a stale checkpoint, then every other reader of
    /// `earned` and `settledAt` after a collect.
    function test_collectEdges() public {
        _plainWorld();
        address[] memory dup = new address[](4);
        dup[0] = list3[0];
        dup[1] = list3[0];
        dup[2] = list3[2];
        dup[3] = list3[0];
        IndexPools.Step[] memory steps = _single(1, 1e20);
        _diff(address(this), address(pools), _swapData(steps));
        _diff(alice, address(pools), abi.encodeCall(IIndexPools.collect, (1, dup)));
        uint256 held = _share(1).balanceOf(alice);
        _diff(alice, shareTokens[0], abi.encodeCall(ERC20.transfer, (bob, held)));
        steps[0] = IndexPools.Step(1, list3[1], list3[0], 1e20, true, 0);
        _diff(address(this), address(pools), _swapData(steps));
        (bool ok, bytes memory ret) =
            _diff(alice, address(pools), abi.encodeCall(IIndexPools.collect, (1, dup)));
        assertTrue(ok);
        uint256[] memory got = abi.decode(ret, (uint256[]));
        for (uint256 i; i < got.length; i++) {
            assertEq(got[i], 0, "zero-share holder collects nothing");
        }
        _diff(bob, address(pools), abi.encodeCall(IIndexPools.collect, (1, dup)));
        _diff(
            address(adapter),
            address(pools),
            abi.encodeCall(IIndexPools.collectFor, (1, carol, dup))
        );
        _diff(address(this), address(pools), _swapData(steps));
        _diff(
            address(this),
            address(pools),
            abi.encodeCall(IIndexPools.setAdapter, (address(adapter), false))
        );
        _diff(bob, address(pools), abi.encodeCall(IIndexPools.toProtocol, (1, carol, dup)));
        _diff(bob, address(pools), abi.encodeCall(IIndexPools.earned, (1, bob)));
        held = _share(1).balanceOf(bob);
        bytes memory ex =
            abi.encodeCall(IIndexPools.exit, (1, held, _zeros(3), new address[](0), FAR));
        _diff(bob, address(pools), ex);
    }

    // ------------------------------------------------------------- directed: nested

    function _mustSwap(IndexPools.Step[] memory steps) internal {
        (bool ok, bytes memory ret) = _diff(address(this), address(pools), _swapData(steps));
        assertTrue(ok, string(ret));
    }

    /// Shared token x: fees in x and y on the inner pool, a share fee on the outer pool, two
    /// steps paying out the inner share (the lazy path after `_syncInner`), then a collect of
    /// every fee token of the outer pool.
    function test_sharedNestedDirected() public {
        (uint256 idB, uint256 idA) = _sharedWorld();
        address shareB = shareTokens[0];
        IndexPools.Step[] memory one = new IndexPools.Step[](1);
        one[0] = IndexPools.Step(idB, x, y, 50e18, true, 0);
        _mustSwap(one);
        one[0] = IndexPools.Step(idB, y, x, 50e18, true, 0);
        _mustSwap(one);
        one[0] = IndexPools.Step(idA, shareB, x, 1e22, true, 0);
        _mustSwap(one);
        IndexPools.Step[] memory two = new IndexPools.Step[](2);
        two[0] = IndexPools.Step(idA, x, shareB, 20e18, true, 0);
        two[1] = IndexPools.Step(idA, x, shareB, 20e18, true, 0);
        _mustSwap(two);
        address[] memory fees = new address[](3);
        fees[0] = shareB;
        fees[1] = x;
        fees[2] = y;
        bytes memory data = abi.encodeCall(IIndexPools.collect, (idA, fees));
        (bool ok, bytes memory ret) = _diff(alice, address(pools), data);
        assertTrue(ok);
        uint256[] memory got = abi.decode(ret, (uint256[]));
        for (uint256 i; i < 3; i++) {
            assertGt(got[i], 0, "every fee token pays");
        }
        _solvent(idB, idA);
        _drain(idB, idA);
    }
}
