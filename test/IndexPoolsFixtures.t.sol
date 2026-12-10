// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console } from "forge-std/console.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld, INestedIndexPools } from "./utils/IndexPoolsNestedWorld.sol";
import {
    Call as BatchCall,
    CustodianActor,
    MockV4Custodian
} from "./IndexPoolsCustodianKit.t.sol";

/// @notice Records runs of the real `IndexPools` for the Lean models in `proofs/` to replay
/// (`proofs/PoolsFixtures.lean`). After every call it prints the raw stored fields the models
/// hold, one `LF ...` line each; `proofs/scripts/record_pools_fixtures.sh` captures them.
/// Does nothing unless `LEAN_FIXTURES=1`, so the normal suite is unchanged.
///
/// Raw storage is read with `vm.load` (the views fold in what is due); every read that a view
/// must equal is asserted against that view here, so a wrong slot fails in forge.
contract IndexPoolsFixturesTest is IndexPoolsNestedWorld {
    uint256 internal constant POOLS_SLOT = 6;
    uint256 internal constant HOLDER_FEES_SLOT = 8;
    uint256 internal constant INNER_POOLS_SLOT = 9;
    uint256 internal constant POOL_SETTLED_SLOT = 11;

    address[] internal toks; // token number -> address; [0] unused
    mapping(address => uint256) internal tokNo;
    address[] internal who; // holder number -> address; [0] is the singleton
    uint256 internal ops;
    uint256 internal refused;
    uint256 internal fields;
    // Token numbers and pool ids of the two runs (storage, to keep the stack shallow).
    uint256 internal t1;
    uint256 internal t2;
    uint256 internal t3;
    uint256 internal t4;
    uint256 internal p1;
    uint256 internal p2;
    uint256 internal p3;
    uint256 internal p4;
    uint256 internal nx;
    uint256 internal ny;
    uint256 internal nz;
    uint256 internal nw;
    uint256 internal b1;
    uint256 internal b2;
    uint256 internal s1;
    uint256 internal s2;
    uint256 internal a1;
    uint256 internal a2;
    uint256 internal cu; // the custodians' holder numbers
    uint256 internal cv;
    uint256 internal ac; // the actor running one-transaction batches

    // ---------------------------------------------------------------- printing

    function _s(uint256 v) internal pure returns (string memory) {
        return vm.toString(v);
    }

    function _line(string memory text) internal pure {
        console.log(string.concat("LF ", text));
    }

    function _n(string memory acc, uint256 v) internal pure returns (string memory) {
        return string.concat(acc, " ", vm.toString(v));
    }

    /// A state line: every number after the first `keys` ones is compared by Lean.
    function _state(string memory text, uint256 values) internal {
        fields += values;
        _line(text);
    }

    // ---------------------------------------------------------------- raw storage

    function _load(uint256 at) internal view returns (uint256) {
        return uint256(vm.load(address(pools), bytes32(at)));
    }

    function _poolBase(uint256 id) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(id, POOLS_SLOT)));
    }

    function _holderBase(uint256 id, address holder) internal pure returns (uint256) {
        bytes32 outer = keccak256(abi.encode(id, HOLDER_FEES_SLOT));
        return uint256(keccak256(abi.encode(holder, outer)));
    }

    function _innerSlot(uint256 id, uint256 k) internal view returns (uint256) {
        return _load(uint256(keccak256(abi.encode(id, INNER_POOLS_SLOT))) + k);
    }

    function _count(uint256 id) internal view returns (uint256 n) {
        // Slot 0: hook (20 bytes), swapFee (8), flags (1, at byte 28).
        n = (_load(_poolBase(id)) >> 224) & 0x0f;
        assertEq(n, pools.pool(id).tokenCount, "count");
    }

    function _feeCount(uint256 id) internal view returns (uint256) {
        return (_load(_poolBase(id) + 1) >> 152) & 0xff;
    }

    function _innerMask(uint256 id) internal view returns (uint256) {
        return (_load(_poolBase(id) + 1) >> 144) & 0xff;
    }

    // ---------------------------------------------------------------- set-up

    function _newToken(uint8 places) internal returns (uint256 no) {
        address token = address(new IndexToken(places));
        toks.push(token);
        no = toks.length - 1;
        tokNo[token] = no;
    }

    function _begin(string memory name) internal {
        _line(string.concat("SCN ", name));
        toks.push(address(0));
        who.push(address(pools));
        who.push(address(this));
        who.push(alice);
        who.push(bob);
        who.push(carol);
        who.push(protocol);
    }

    function _newPool(
        uint256 creator,
        uint256[] memory nos,
        uint256[] memory weights,
        uint256 fee
    ) internal returns (uint256 id) {
        address[] memory list = new address[](nos.length);
        for (uint256 i; i < nos.length; i++) {
            list[i] = toks[nos[i]];
        }
        list = _sort(list);
        vm.prank(who[creator]);
        id = pools.create("Index", "IDX", list, weights, fee, address(0));
        address share = pools.pool(id).share;
        toks.push(share);
        tokNo[share] = toks.length - 1;
    }

    /// Funds and approves every holder for every token, then prints what `create` fixed.
    function _config() internal {
        for (uint256 h = 1; h < who.length; h++) {
            for (uint256 t = 1; t < toks.length; t++) {
                if (pools.idOf(toks[t]) == 0) IndexToken(toks[t]).mint(who[h], 1e36);
                vm.prank(who[h]);
                ERC20(toks[t]).approve(address(pools), type(uint256).max);
            }
        }
        _line(_n(_n(_n("DIMS", toks.length - 1), who.length - 1), pools.poolCount()));
        _line(_n("PROTO", 5));
        for (uint256 h = 1; h < who.length; h++) {
            if (!pools.isCustodian(who[h])) continue;
            (address active,,) = pools.collectorOf(who[h]);
            _line(_n(_n("CUST", h), _no(active)));
        }
        for (uint256 t = 1; t < toks.length; t++) {
            _line(_n(_n("IDOF", t), pools.idOf(toks[t])));
        }
        for (uint256 id = 1; id <= pools.poolCount(); id++) {
            uint256 base = _poolBase(id);
            uint256 n = _count(id);
            address[] memory list = pools.tokens(id);
            uint256[] memory w = pools.weights(id);
            assertEq(list.length, n, "count");
            string memory head = _n(_n("POOL", id), n);
            head = _n(head, (_load(base) >> 160) & type(uint64).max);
            head = _n(head, _feeCount(id));
            _line(_n(head, tokNo[pools.pool(id).share]));
            assertEq((_load(base) >> 160) & type(uint64).max, pools.pool(id).swapFee, "fee");
            for (uint256 k; k < n; k++) {
                uint256 cfg = _load(base + 5 + k);
                assertEq(address(uint160(cfg)), list[k], "token");
                assertEq((cfg >> 160) & type(uint64).max, w[k], "weight");
                string memory row = _n(_n(_n("TOKEN", id), k), tokNo[list[k]]);
                row = _n(row, 10 ** ((cfg >> 224) & 0xff));
                row = _n(row, w[k]);
                uint256 inner = _innerMask(id) & (1 << k) != 0 ? _innerSlot(id, k) : 0;
                row = _n(row, inner & type(uint128).max);
                for (uint256 j; j < 8; j++) {
                    row = _n(row, (inner >> (128 + 8 * j)) & 0xff);
                }
                _line(row);
            }
            address[] memory fees = nested.feeTokens(id);
            assertEq(fees.length, _feeCount(id), "feeCount");
            for (uint256 f; f < fees.length; f++) {
                _line(_n(_n(_n("FEETOK", id), f), tokNo[fees[f]]));
            }
        }
        _dump();
    }

    // ---------------------------------------------------------------- the state

    function _dumpPool(uint256 id) internal {
        uint256 base = _poolBase(id);
        uint256 n = _count(id);
        uint256 feeCount = _feeCount(id);
        uint256 supply = _load(base + 1) & type(uint128).max;
        assertEq(supply, pools.totalSupply(id), "supply");
        _state(_n(_n(_n("P", id), pools.pool(id).started ? 1 : 0), supply), 2);
        uint256[] memory bals = pools.balances(id);
        for (uint256 k; k < n; k++) {
            uint256 stored = (_load(base + 13 + k / 2) >> (128 * (k % 2))) & type(uint128).max;
            assertEq(stored, bals[k], "stored");
            uint256 rel = _load(base + 17 + k);
            string memory row = _n(_n(_n("B", id), k), stored);
            row = _n(row, rel & type(uint128).max);
            row = _n(row, (rel >> 128) & type(uint48).max);
            row = _n(row, (rel >> 176) & type(uint48).max);
            row = _n(row, (_load(base + 4) >> (32 * k)) & type(uint32).max);
            uint256 level = _load(base + 25 + 2 * k);
            row = _n(_n(row, level & type(uint128).max), level >> 128);
            level = _load(base + 26 + 2 * k);
            row = _n(_n(row, level & type(uint128).max), level >> 128);
            _state(row, 9);
        }
        // the releases of the fee indices past the basket (only `giveBack` fills them)
        for (uint256 f = n; f < feeCount; f++) {
            uint256 rel = _load(f < 8 ? base + 17 + f : base + 57 + (f - 8));
            string memory row = _n(_n(_n("R", id), f), rel & type(uint128).max);
            row = _n(row, (rel >> 128) & type(uint48).max);
            _state(_n(row, (rel >> 176) & type(uint48).max), 3);
        }
        for (uint256 f; f < feeCount; f++) {
            _state(_n(_n(_n("Q", id), f), _load(base + 41 + f)), 1);
        }
        _dumpHolders(id, feeCount);
        _dumpSynced(id, n);
    }

    function _dumpHolders(uint256 id, uint256 feeCount) internal {
        address share = pools.pool(id).share;
        for (uint256 h; h < who.length; h++) {
            _state(_n(_n(_n("H", id), h), ERC20(share).balanceOf(who[h])), 1);
            uint256 at = _holderBase(id, who[h]);
            for (uint256 f; f < feeCount; f++) {
                string memory row = _n(_n(_n("V", id), h), f);
                _state(_n(_n(row, _load(at + 2 * f)), _load(at + 2 * f + 1)), 2);
            }
        }
    }

    function _dumpSynced(uint256 id, uint256 n) internal {
        uint256 mask = _innerMask(id);
        for (uint256 k; k < n; k++) {
            if (mask & (1 << k) == 0) continue;
            uint256 innerId = _innerSlot(id, k) & type(uint128).max;
            bytes32 outer = keccak256(abi.encode(innerId, POOL_SETTLED_SLOT));
            uint256 at = uint256(keccak256(abi.encode(id, outer)));
            for (uint256 j; j < _count(innerId); j++) {
                _state(_n(_n(_n(_n("Y", innerId), id), j), _load(at + j)), 1);
            }
        }
    }

    function _dump() internal {
        for (uint256 id = 1; id <= pools.poolCount(); id++) {
            _dumpPool(id);
        }
        for (uint256 t = 1; t < toks.length; t++) {
            string memory row = _n(_n("W", t), pools.owed(toks[t]));
            _state(_n(row, ERC20(toks[t]).balanceOf(address(pools))), 2);
            for (uint256 h = 1; h < who.length; h++) {
                _state(_n(_n(_n("X", h), t), pools.deferred(who[h], toks[t])), 1);
            }
        }
        for (uint256 h = 1; h < who.length; h++) {
            if (!pools.isCustodian(who[h])) continue;
            (address active, address pending, uint256 at) = pools.collectorOf(who[h]);
            _state(_n(_n(_n(_n("K", h), _no(active)), _no(pending)), at), 3);
        }
        _state(_n("T", vm.getBlockTimestamp()), 1);
    }

    /// The holder number of `a`; zero (the contract itself) for the zero address.
    function _no(address a) internal view returns (uint256) {
        for (uint256 h = 1; h < who.length; h++) {
            if (who[h] == a) return h;
        }
        assertEq(a, address(0), "unknown holder");
        return 0;
    }

    // ---------------------------------------------------------------- the operations

    /// Makes the call as holder `h`, checks the outcome is the intended one, prints it and
    /// the state after it.
    function _do(
        string memory text,
        uint256 h,
        address target,
        bytes memory data,
        bool expected
    ) internal {
        _line(string.concat("OP ", text));
        vm.prank(who[h]);
        (bool ok, bytes memory out) = target.call(data);
        assertEq(ok, expected, text);
        ops++;
        if (!ok) refused++;
        // A refusal is recorded with its error selector, as a number.
        _line(_n(_n("RES", ok ? 1 : 0), ok || out.length < 4 ? 0 : uint32(bytes4(out))));
        _dump();
    }

    function _bal(uint256 id, uint256 no) internal view returns (uint256) {
        return pools.balances(id)[_indexOf(pools.tokens(id), toks[no])];
    }

    function _index(uint256 id, uint256 no) internal view returns (uint256) {
        return _indexOf(pools.tokens(id), toks[no]);
    }

    /// `amounts[k]` for the pool's token `k`, from `(token number, amount)` pairs.
    function _amounts(uint256 id, uint256[] memory pairs)
        internal
        view
        returns (uint256[] memory amounts)
    {
        amounts = new uint256[](_count(id));
        for (uint256 i; i < pairs.length; i += 2) {
            amounts[_index(id, pairs[i])] = pairs[i + 1];
        }
    }

    function _start(uint256 h, uint256 id, uint256[] memory pairs, uint256 shares, bool ok)
        internal
    {
        uint256[] memory amounts = _amounts(id, pairs);
        string memory text = _n(_n(_n("start", id), h), shares);
        for (uint256 k; k < amounts.length; k++) {
            text = _n(text, amounts[k]);
        }
        _do(
            text, h, address(pools), abi.encodeCall(pools.start, (id, amounts, shares, FAR)), ok
        );
    }

    function _join(uint256 h, uint256 id, uint256 shares, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.join, (id, shares, _maxes(_count(id)), FAR));
        _do(_n(_n(_n("join", id), h), shares), h, address(pools), data, ok);
    }

    /// `mask` bit `k` defers the pool's token `k`.
    function _exit(uint256 h, uint256 id, uint256 shares, uint256 mask, bool ok) internal {
        address[] memory list = pools.tokens(id);
        uint256 picked;
        for (uint256 k; k < list.length; k++) {
            if (mask & (1 << k) != 0) picked++;
        }
        address[] memory deferring = new address[](picked);
        picked = 0;
        for (uint256 k; k < list.length; k++) {
            if (mask & (1 << k) != 0) deferring[picked++] = list[k];
        }
        bytes memory data =
            abi.encodeCall(pools.exit, (id, shares, _zeros(list.length), deferring, FAR));
        _do(_n(_n(_n(_n("exit", id), h), shares), mask), h, address(pools), data, ok);
    }

    function _donate(uint256 h, uint256 id, uint256 no, uint256 amount, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.donate, (id, toks[no], amount));
        string memory text = _n(_n(_n(_n("donate", id), h), _index(id, no)), amount);
        _do(text, h, address(pools), data, ok);
    }

    /// The fee tokens at the fee indices set in `mask`, and those indices as text.
    function _feeList(uint256 id, uint256 mask)
        internal
        view
        returns (address[] memory list, string memory text)
    {
        address[] memory fees = nested.feeTokens(id);
        uint256 picked;
        for (uint256 f; f < fees.length; f++) {
            if (mask & (1 << f) != 0) picked++;
        }
        list = new address[](picked);
        picked = 0;
        for (uint256 f; f < fees.length; f++) {
            if (mask & (1 << f) == 0) continue;
            list[picked++] = fees[f];
            text = _n(text, f);
        }
    }

    /// Collects the fee tokens at the fee indices set in `mask`.
    function _collect(uint256 h, uint256 id, uint256 mask) internal {
        _collect(h, id, mask, true);
    }

    function _collect(uint256 h, uint256 id, uint256 mask, bool ok) internal {
        (address[] memory list, string memory fs) = _feeList(id, mask);
        string memory text = string.concat(_n(_n("collect", id), h), fs);
        _do(text, h, address(pools), abi.encodeCall(pools.collect, (id, list)), ok);
    }

    /// `collectFor` of custodian `cust`'s fees, called by (and paid to) holder `h`.
    function _collectFor(uint256 h, uint256 id, uint256 cust, uint256 mask, bool ok) internal {
        (address[] memory list, string memory fs) = _feeList(id, mask);
        string memory text = string.concat(_n(_n(_n("collectFor", id), cust), h), fs);
        bytes memory data = abi.encodeCall(pools.collectFor, (id, who[cust], list));
        _do(text, h, address(pools), data, ok);
    }

    /// `giveBack` of custodian `cust`'s fees, called by holder `h`.
    function _giveBack(uint256 h, uint256 id, uint256 cust, uint256 mask, bool ok) internal {
        (address[] memory list, string memory fs) = _feeList(id, mask);
        string memory text = string.concat(_n(_n(_n("giveBack", id), cust), h), fs);
        bytes memory data = abi.encodeCall(pools.giveBack, (id, who[cust], list));
        _do(text, h, address(pools), data, ok);
    }

    function _propose(uint256 h, uint256 cust, uint256 coll, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.proposeCollector, (who[cust], who[coll]));
        _do(_n(_n(_n("propose", h), cust), coll), h, address(pools), data, ok);
    }

    function _activate(uint256 h, uint256 cust, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.activateCollector, (who[cust]));
        _do(_n(_n("activate", h), cust), h, address(pools), data, ok);
    }

    function _cancel(uint256 h, uint256 cust, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.cancelCollector, (who[cust]));
        _do(_n(_n("cancel", h), cust), h, address(pools), data, ok);
    }

    function _revoke(uint256 h, uint256 cust, bool ok) internal {
        bytes memory data = abi.encodeCall(pools.revokeCollector, (who[cust]));
        _do(_n(_n("revoke", h), cust), h, address(pools), data, ok);
    }

    function _claim(uint256 h, uint256 no, uint256 recipient, bool ok) internal {
        bytes memory data =
            abi.encodeWithSignature("claim(address,address)", toks[no], who[recipient]);
        _do(_n(_n(_n("claim", h), no), recipient), h, address(pools), data, ok);
    }

    function _pay(uint256 no) internal {
        _do(
            _n("pay", no),
            1,
            address(pools),
            abi.encodeCall(pools.payProtocol, (toks[no])),
            true
        );
    }

    function _transfer(uint256 id, uint256 from, uint256 to, uint256 amount, bool ok) internal {
        bytes memory data = abi.encodeCall(ERC20.transfer, (who[to], amount));
        string memory text = _n(_n(_n(_n("transfer", id), from), to), amount);
        _do(text, from, pools.pool(id).share, data, ok);
    }

    function _warp(uint256 secs) internal {
        _line(_n("OP warp", secs));
        vm.warp(vm.getBlockTimestamp() + secs);
        ops++;
        _line("RES 1 0");
        _dump();
    }

    function _st(
        uint256 id,
        uint256 noIn,
        uint256 noOut,
        uint256 amount,
        bool exactIn,
        uint256 limit
    ) internal view returns (IndexPools.Step memory) {
        return IndexPools.Step({
            id: id,
            tokenIn: toks[noIn],
            tokenOut: toks[noOut],
            amount: amount,
            exactIn: exactIn,
            limit: limit
        });
    }

    function _in(uint256 id, uint256 noIn, uint256 noOut, uint256 amount)
        internal
        view
        returns (IndexPools.Step memory)
    {
        return _st(id, noIn, noOut, amount, true, 0);
    }

    function _swap(uint256 h, uint256 recipient, IndexPools.Step[] memory steps, bool ok)
        internal
    {
        bytes memory data = abi.encodeCall(pools.swap, (steps, who[recipient], FAR));
        _do(_swapText(h, recipient, steps), h, address(pools), data, ok);
    }

    function _swapText(uint256 h, uint256 recipient, IndexPools.Step[] memory steps)
        internal
        view
        returns (string memory text)
    {
        text = _n(_n(_n("swap", h), recipient), steps.length);
        for (uint256 i; i < steps.length; i++) {
            IndexPools.Step memory step = steps[i];
            address[] memory list = pools.tokens(step.id);
            text = _n(_n(text, step.id), _indexOf(list, step.tokenIn));
            // The same token twice is recorded as the same index twice.
            text = _n(text, _indexOf(list, step.tokenOut));
            text = _n(_n(_n(text, step.amount), step.exactIn ? 1 : 0), step.limit);
        }
    }

    /// One transaction run by the actor (holder `ac`): `texts[i]` records `calls[i]` as the
    /// model's operation. The whole batch is accepted or refused.
    function _batch(string[] memory texts, BatchCall[] memory calls, bool expected) internal {
        _line(_n("OP batch", texts.length));
        for (uint256 i; i < texts.length; i++) {
            _line(string.concat("SUB ", texts[i]));
        }
        (bool ok, bytes memory out) = who[ac].call(abi.encodeCall(CustodianActor.run, (calls)));
        assertEq(ok, expected, texts[0]);
        ops++;
        if (!ok) refused++;
        _line(_n(_n("RES", ok ? 1 : 0), ok || out.length < 4 ? 0 : uint32(bytes4(out))));
        _dump();
    }

    /// Custodian `cust` sends `amount` shares of pool `id` to the actor; the actor's swap;
    /// the actor sends them to custodian `back`.
    function _takeSwapReturn(
        uint256 id,
        uint256 cust,
        IndexPools.Step[] memory steps,
        uint256 back,
        uint256 amount,
        bool ok
    ) internal {
        address share = pools.pool(id).share;
        uint256 count = steps.length == 0 ? 2 : 3;
        string[] memory texts = new string[](count);
        BatchCall[] memory calls = new BatchCall[](count);
        texts[0] = _n(_n(_n(_n("transfer", id), cust), ac), amount);
        calls[0] = BatchCall(
            who[cust], abi.encodeCall(MockV4Custodian.take, (share, who[ac], amount))
        );
        if (steps.length != 0) {
            texts[1] = _swapText(ac, ac, steps);
            calls[1] =
                BatchCall(address(pools), abi.encodeCall(pools.swap, (steps, who[ac], FAR)));
        }
        texts[count - 1] = _n(_n(_n(_n("transfer", id), ac), back), amount);
        calls[count - 1] = BatchCall(share, abi.encodeCall(ERC20.transfer, (who[back], amount)));
        _batch(texts, calls, ok);
    }

    function _one(IndexPools.Step memory a) internal pure returns (IndexPools.Step[] memory s) {
        s = new IndexPools.Step[](1);
        s[0] = a;
    }

    function _two(IndexPools.Step memory a, IndexPools.Step memory b)
        internal
        pure
        returns (IndexPools.Step[] memory s)
    {
        s = new IndexPools.Step[](2);
        s[0] = a;
        s[1] = b;
    }

    function _list(uint256 a, uint256 b) internal pure returns (uint256[] memory l) {
        l = new uint256[](2);
        l[0] = a;
        l[1] = b;
    }

    function _list(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory l) {
        l = new uint256[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    function _pairs(uint256 a, uint256 x, uint256 b, uint256 y)
        internal
        pure
        returns (uint256[] memory l)
    {
        l = new uint256[](4);
        l[0] = a;
        l[1] = x;
        l[2] = b;
        l[3] = y;
    }

    function _pairs(uint256 a, uint256 x, uint256 b, uint256 y, uint256 c, uint256 z)
        internal
        pure
        returns (uint256[] memory l)
    {
        l = new uint256[](6);
        l[0] = a;
        l[1] = x;
        l[2] = b;
        l[3] = y;
        l[4] = c;
        l[5] = z;
    }

    function _finish() internal view {
        _line(_n(_n(_n("END", ops), refused), fields));
    }

    // ---------------------------------------------------------------- (a) plain pools

    /// Three pools sharing tokens of 18, 6 and 8 decimals, with different weights and fees,
    /// and a fourth that never starts. Holders: 1 this, 2 alice, 3 bob, 4 carol, 5 protocol.
    function testRecordPlain() public {
        if (vm.envOr("LEAN_FIXTURES", uint256(0)) == 0) return;
        _plainSetup();
        _plainSwaps();
        _plainDonations();
        _plainExits();
        _finish();
    }

    function _plainSetup() internal {
        _begin("plain");
        t1 = _newToken(18);
        t2 = _newToken(6);
        t3 = _newToken(8);
        t4 = _newToken(18);
        p1 = _newPool(1, _list(t1, t2), _weights(5e17, 5e17), 3e15);
        p2 = _newPool(1, _list(t1, t2, t3), _weights3(), 1e15);
        p3 = _newPool(1, _list(t3, t4), _weights(8e17, 2e17), 1e16);
        p4 = _newPool(1, _list(t1, t4), _weights(5e17, 5e17), 3e15);
        _config();

        _start(1, p1, _pairs(t1, 1000e18, t2, 1000e6), 1e24, true);
        _start(1, p1, _pairs(t1, 1000e18, t2, 1000e6), 1e24, false);
        _start(1, p2, _pairs(t1, 2000e18, t2, 1500e6, t3, 1000e8), 1e24, true);
        _start(1, p3, _pairs(t3, 500e8, t4, 800e18), 5e23, true);
        _join(2, p1, 1e23, true);
        _join(3, p2, 2e23, true);
        _join(4, p3, 1e23, true);
        _join(2, p4, 1e20, false);
        _join(2, p1, 0, false);
    }

    function _plainSwaps() internal {
        _swap(2, 2, _one(_in(p1, t1, t2, 10e18)), true);
        _swap(3, 4, _one(_st(p2, t3, t1, 5e18, false, FAR)), true);
        _swap(4, 4, _two(_in(p1, t2, t1, 20e6), _in(p3, t3, t4, 3e8)), true);
        _swap(2, 2, _two(_in(p1, t1, t2, 5e18), _in(p2, t2, t3, FAR)), true);
        _swap(3, 3, _two(_in(p1, t1, t2, 8e18), _in(p2, t2, t1, FAR)), true);
        _swap(2, 2, _one(_in(p1, t1, t1, 1e18)), false);
        _swap(2, 2, _one(_in(p1, t1, t2, 900e18)), false);
        _swap(2, 2, new IndexPools.Step[](0), false);
        _swap(2, 2, _one(_in(p1, t1, t2, FAR)), false);
        _swap(2, 2, _one(_st(p1, t1, t2, 1e18, true, 1e30)), false);
        _swap(2, 0, _one(_in(p1, t1, t2, 1e18)), false);
        _swap(2, 2, _one(_in(p4, t1, t4, 1e18)), false);
        _swap(2, 2, _one(_in(p1, t1, t2, 10)), false);
    }

    function _plainDonations() internal {
        _donate(4, p1, t1, 100e18, true);
        _warp(6 hours);
        _swap(2, 2, _one(_in(p1, t2, t1, 3e6)), true);
        _donate(3, p1, t1, 50e18, true);
        _donate(2, p2, t3, 10e8, true);
        _warp(3 hours);
        _collect(2, p1, 3);
        _join(3, p1, 5e22, true);
        _warp(30 hours);
        _swap(3, 3, _one(_in(p1, t1, t2, 4e18)), true);
        _swap(3, 3, _one(_st(p2, t1, t3, 2e8, false, 1e15)), false);
    }

    function _plainExits() internal {
        _exit(2, p1, 5e22, 1 << _index(p1, t2), true);
        _claim(2, t2, 2, true);
        _exit(3, p2, 1e23, 7, true);
        _claim(3, t1, 4, true);
        _claim(3, t2, 0, false);
        _exit(4, p3, 2e23, 0, false);
        _transfer(p2, 3, 4, 5e22, true);
        _swap(4, 4, _one(_in(p2, t1, t3, 6e18)), true);
        _transfer(p2, 3, 4, 5e22, true);
        _transfer(p2, 3, 4, 1, false);
        _collect(4, p2, 7);
        _collect(3, p2, 5);
        _transfer(p1, 2, 0, 1, false);
        _donate(4, p3, t4, 0, false);
        _pay(t1);
        _pay(t2);
        _pay(t4);
        _warp(49 hours);
        _swap(2, 2, _one(_in(p3, t4, t3, 2e18)), true);
        _swap(2, 2, _one(_in(p3, t4, t3, 200e18)), false);
        // A fifth of T2 out, then a second cut that would pass 30% in the window: refused
        // by the outflow limit; a smaller one is allowed.
        _swap(2, 2, _one(_st(p1, t1, t2, _bal(p1, t2) / 5, false, FAR)), true);
        _swap(2, 2, _one(_st(p1, t1, t2, _bal(p1, t2) / 5, false, FAR)), false);
        _swap(2, 2, _one(_st(p1, t1, t2, _bal(p1, t2) / 20, false, FAR)), true);
        _exit(1, p1, 1e23, 0, true);
        _collect(1, p1, 3);
        _claim(3, t3, 3, true);
        _pay(t3);
    }

    // ---------------------------------------------------------------- (b) nested pools

    /// Inner pools B1 `[X, Y]` and B2 `[Y, Z]`; outer pools A1 `[S_B1, S_B2, W]` (by alice)
    /// and A2 `[S_B1, Z]` (by bob), both created before the inner pools start.
    function testRecordNested() public {
        if (vm.envOr("LEAN_FIXTURES", uint256(0)) == 0) return;
        _nestedSetup();
        _nestedSwaps();
        _nestedDonationsAndExits();
        _nestedTransfersAndTail();
        _finish();
    }

    function _nestedSetup() internal {
        _begin("nested");
        nx = _newToken(18);
        ny = _newToken(6);
        nz = _newToken(18);
        nw = _newToken(18);
        b1 = _newPool(1, _list(nx, ny), _weights(5e17, 5e17), 3e15);
        s1 = toks.length - 1;
        b2 = _newPool(1, _list(ny, nz), _weights(4e17, 6e17), 1e15);
        s2 = toks.length - 1;
        a1 = _newPool(2, _list(s1, s2, nw), _weights3(), 3e15);
        a2 = _newPool(3, _list(s1, nz), _weights(5e17, 5e17), 2e15);
        _config();

        _start(1, b1, _pairs(nx, 1000e18, ny, 1000e6), 1e24, true);
        _start(1, b2, _pairs(ny, 2000e6, nz, 1000e18), 1e24, true);
        _join(2, b1, 3e23, true);
        _join(2, b2, 3e23, true);
        _join(3, b1, 2e23, true);
        _join(3, b2, 1e23, true);
        _swap(4, 4, _one(_in(b1, nx, ny, 10e18)), true);
        _start(2, a1, _pairs(s1, 1e23, s2, 1e23, nw, 500e18), 1e24, true);
        _start(3, a2, _pairs(s1, 1e23, nz, 100e18), 1e24, true);
        _swap(4, 4, _one(_in(b1, ny, nx, 15e6)), true);
        _swap(4, 4, _one(_in(b2, ny, nz, 12e6)), true);
        _join(3, a1, 1e23, true);
        _join(3, a1, 0, false);
    }

    function _nestedSwaps() internal {
        // Shares in, out (to another holder) and share for share.
        _swap(2, 2, _one(_in(a1, s1, nw, 1e21)), true);
        _swap(2, 4, _one(_in(a1, nw, s2, 5e18)), true);
        _swap(3, 3, _one(_in(a1, s1, s2, 1e21)), true);
        _swap(2, 2, _one(_st(a1, nw, s1, 3e20, false, FAR)), true);
        // A step on B1 before a step that moves its share: allowed.
        _swap(2, 2, _two(_in(b1, nx, ny, 5e18), _in(a1, s1, nw, 5e20)), true);
        // The forbidden orders, share in and share out.
        _swap(2, 2, _two(_in(a1, s1, nw, 5e20), _in(b1, nx, ny, 5e18)), false);
        _swap(2, 2, _two(_in(a1, nw, s1, 1e18), _in(b1, nx, ny, 5e18)), false);
        _swap(4, 4, _two(_in(b1, nx, ny, 4e18), _in(b2, ny, nz, FAR)), true);
        // A share out of one outer pool and into the other: its net is zero.
        _swap(2, 2, _two(_in(a2, nz, s1, 2e18), _in(a1, s1, nw, FAR)), true);
        _swap(3, 2, _two(_in(a1, nw, s1, 2e18), _in(a2, s1, nz, FAR)), true);
    }

    function _nestedDonationsAndExits() internal {
        _donate(2, a1, s1, 1e21, true);
        _donate(4, b1, nx, 50e18, true);
        _warp(8 hours);
        _swap(4, 4, _one(_in(b2, nz, ny, 3e18)), true);
        _collect(2, a1, 0x38);
        _collect(3, a1, 0x3f);
        _collect(2, b1, 3);
        _transfer(b1, 3, 2, 1e22, true);
        _warp(20 hours);
        _exit(3, a1, 5e22, 0, true);
        // Deferring an inner pool's share is refused (`ShareDeferred`); a plain token is not.
        _exit(3, a2, 2e23, 1 << _index(a2, s1), false);
        _exit(2, a1, 1e23, 7, false);
        _exit(3, a2, 2e23, 1 << _index(a2, nz), true);
        _claim(3, nz, 3, true);
        _exit(2, a1, 1e23, 1 << _index(a1, nw), true);
        _claim(2, nw, 4, true);
        _claim(2, s1, 0, false);
        _pay(s1);
        _pay(nx);
        _pay(nw);
    }

    function _nestedTransfersAndTail() internal {
        _transfer(a1, 2, 4, 4e23, true);
        _swap(4, 4, _one(_in(b1, nx, ny, 6e18)), true);
        _swap(4, 4, _one(_in(a1, s2, nw, 1e20)), true);
        _transfer(a1, 2, 4, _share(a1).balanceOf(alice), true);
        _collect(4, a1, 0x3f);
        _collect(2, a1, 0x3f);
        _transfer(b1, 2, 0, 1, false);
        _transfer(a1, 4, 0, 1, false);
        _donate(2, a1, s2, 0, false);
        _warp(30 hours);
        _collect(1, b1, 3);
        _collect(5, b1, 3);
        _exit(1, b2, 1e23, 0, true);
        _exit(4, a1, 1e23, 1 << _index(a1, nw), true);
        _claim(4, nw, 4, true);
        _pay(s2);
        _pay(s1);
        _collect(4, a2, 0xf);
    }

    // ---------------------------------------------------------------- (c) custodians

    /// Custodians U (holder 6, no collector) and V (holder 7, collector carol) of a singleton
    /// with inner pool B `[X, Y]` and outer pool A `[S_B, Z]`, whose fee indices 2 and 3 (the
    /// inner pool's tokens) are past its basket.
    function testRecordCustodian() public {
        if (vm.envOr("LEAN_FIXTURES", uint256(0)) == 0) return;
        _custodianSetup();
        _custodianFees();
        _custodianCollectors();
        _finish();
    }

    function _custodianSetup() internal {
        address[] memory custodians = new address[](2);
        custodians[0] = address(new MockV4Custodian());
        custodians[1] = address(new MockV4Custodian());
        address[] memory collectors = new address[](2);
        collectors[1] = carol;
        _deployPools(custodians, collectors);
        nested = INestedIndexPools(address(pools));
        _begin("custodian");
        who.push(custodians[0]);
        cu = who.length - 1;
        who.push(custodians[1]);
        cv = who.length - 1;
        who.push(address(new CustodianActor()));
        ac = who.length - 1;
        nx = _newToken(18);
        ny = _newToken(6);
        nz = _newToken(18);
        b1 = _newPool(1, _list(nx, ny), _weights(5e17, 5e17), 3e15);
        s1 = toks.length - 1;
        a1 = _newPool(2, _list(s1, nz), _weights(5e17, 5e17), 2e15);
        _config();

        _start(1, b1, _pairs(nx, 1000e18, ny, 1000e6), 1e24, true);
        _join(2, b1, 3e23, true);
        _join(3, b1, 2e23, true);
        _start(2, a1, _pairs(s1, 1e23, nz, 100e18), 1e24, true);
        _join(3, a1, 2e23, true);
        _swap(4, 4, _one(_in(a1, nz, s1, 1e18)), true);
        _swap(4, 4, _one(_in(b1, nx, ny, 10e18)), true);
    }

    function _custodianFees() internal {
        // Shares into the custodians: no fees move with them.
        _transfer(a1, 3, cu, 1e23, true);
        _transfer(a1, 2, cv, 2e23, true);
        _transfer(b1, 2, cu, 5e22, true);
        _swap(4, 4, _one(_in(b1, ny, nx, 12e6)), true);
        _swap(4, 4, _one(_in(a1, nz, s1, 2e18)), true);
        _swap(3, 3, _one(_in(b1, nx, ny, 5e18)), true);
        // A custodian may not collect; only its active collector may, for it.
        _collect(cu, a1, 0xf, false);
        _collectFor(4, a1, cv, 0xf, true);
        _collectFor(2, a1, cv, 0x3, false);
        _collectFor(4, a1, cu, 0x3, false);
        // Back to the holders, the inner pool's tokens (fee indices 2, 3) included.
        _giveBack(3, a1, cu, 0xf, true);
        _giveBack(3, a1, cv, 0x3, false);
        _giveBack(2, b1, cu, 0x3, true);
        _warp(6 hours);
        _collect(2, a1, 0xf);
        _collect(3, a1, 0xf);
        // Out of a custodian, and from one custodian to the other.
        _transfer(a1, cu, 2, 5e22, true);
        _transfer(a1, cv, cu, 1e22, true);
    }

    function _custodianCollectors() internal {
        _revoke(2, cv, false);
        _revoke(1, cv, true);
        _collectFor(4, a1, cv, 0xf, false);
        _giveBack(3, a1, cv, 0xf, true);
        _propose(1, cu, 3, true);
        _propose(1, cu, cv, false);
        _propose(2, cu, 3, false);
        _activate(2, cu, false);
        _warp(7 days);
        _activate(2, cu, true);
        _swap(4, 4, _one(_in(b1, nx, ny, 3e18)), true);
        _swap(4, 4, _one(_in(a1, nz, s1, 1e18)), true);
        _collectFor(3, a1, cu, 0xf, true);
        _giveBack(2, a1, cu, 0x1, false);
        _propose(1, cv, 4, true);
        _cancel(1, cv, true);
        _activate(2, cv, false);
        _cancel(2, cv, false);
        _collect(3, b1, 3);
        _custodianFlash();
    }

    /// One-transaction batches through the actor: the flash guard (`FlashedCustodian`).
    function _custodianFlash() internal {
        IndexPools.Step[] memory none = new IndexPools.Step[](0);
        // Out of V and back, nothing in between: accepted.
        _takeSwapReturn(a1, cv, none, cv, 1e21, true);
        // Out of V, a swap on A, back into V: refused.
        _takeSwapReturn(a1, cv, _one(_in(a1, nz, s1, 1e18)), cv, 1e21, false);
        // Out of V, a swap on B (A's inner pool), back into V: the return's sync passes B's
        // new fee to A and raises A's epoch first: refused.
        _takeSwapReturn(a1, cv, _one(_in(b1, nx, ny, 1e18)), cv, 1e21, false);
        // Out of V, a swap on A, into U instead: accepted (the guard is per custodian).
        _takeSwapReturn(a1, cv, _one(_in(a1, nz, s1, 1e18)), cu, 1e21, true);
        // Shares of B out of U, a swap on A, back into U: accepted (B's epoch is untouched).
        _takeSwapReturn(b1, cu, _one(_in(a1, nz, s1, 1e18)), cu, 1e21, true);
    }
}
