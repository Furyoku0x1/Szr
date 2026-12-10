// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";
import { NestedHolder } from "./utils/IndexPoolsNestedHandlerBase.sol";
import { NestedHandlerFull } from "./utils/IndexPoolsNestedHandlerFull.sol";

/// @dev Invariant suite for nested index pools (spec `index-nested.md`, "Tests required" 1).
/// Inner pools B1 {T0,T1,T2} and B2 {T1,T2,T3}; outer A1 {S_B1,S_B2,T4} and A2 {S_B1,T0};
/// plain P {T0,T4}. Pool ids 1 to 5 in that order. Four actors, a contract holder that never
/// collects, a flasher, the creator, DEAD and the protocol hold shares. N0 to N6 are checked
/// from ghosts kept in the handler, not from the contract's own figures.
contract IndexPoolsNestedInvariantTest is IndexPoolsNestedWorld {
    uint256 internal constant POOLS = 5;
    uint256 internal constant UNI = 7;
    uint256 internal constant FUNDS = 1e34;
    string internal constant STATS = "test/data/nested-inv-stats.txt";

    NestedHandlerFull internal handler;
    NestedHolder internal sink;
    address internal flasher = makeAddr("flasher");
    address[] internal toks;
    address[] internal actors;
    address[] internal uni;
    address[] internal everyone;

    function setUp() public override {
        super.setUp();
        uint8[] memory places = new uint8[](5);
        places[0] = 6;
        places[1] = 18;
        places[2] = 8;
        places[3] = 12;
        places[4] = 3;
        toks = _tokens(places);
        sink = new NestedHolder();
        for (uint256 index; index < 4; index++) {
            actors.push(makeAddr(string.concat("nactor", vm.toString(index))));
            _fundAll(actors[index], toks, FUNDS);
        }
        _fundAll(flasher, toks, FUNDS);
        _makePools();
        _shareOut();
        _approveShares();
        handler = new NestedHandlerFull(nested, toks, actors, sink, flasher, address(this));
        for (uint256 i; i < handler.holderCount(); i++) {
            everyone.push(handler.holderAt(i));
        }
        for (uint256 i; i < 5; i++) {
            uni.push(toks[i]);
        }
        uni.push(pools.pool(1).share);
        uni.push(pools.pool(2).share);
        vm.warp(1_700_000_000);
        targetContract(address(handler));
    }

    // ---------------------------------------------------------------- world

    function _makePools() internal {
        uint256[] memory w3 = new uint256[](3);
        w3[0] = 3e17;
        w3[1] = 3e17;
        w3[2] = 4e17;
        uint256[] memory w3b = new uint256[](3);
        w3b[0] = 5e17;
        w3b[1] = 2e17;
        w3b[2] = 3e17;
        _plainPool(_three(toks[0], toks[1], toks[2]), w3, 3e15, 1e6);
        _plainPool(_three(toks[1], toks[2], toks[3]), w3b, 8e15, 9e5);
        address sb1 = pools.pool(1).share;
        address sb2 = pools.pool(2).share;
        _outerPool(_tripleSorted(sb1, sb2, toks[4]), w3, 5e15);
        _outerPool(_pairSorted(sb1, toks[0]), _weights(6e17, 4e17), 1e16);
        _outerPool(_pairSorted(toks[0], toks[4]), _weights(5e17, 5e17), 2e15);
    }

    function _three(address a, address b, address c)
        internal
        pure
        returns (address[] memory l)
    {
        l = new address[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    function _plainPool(
        address[] memory list,
        uint256[] memory weights,
        uint256 fee,
        uint256 units
    ) internal {
        uint256 id = _create(list, weights, fee, address(0), 0);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            amounts[i] = (units + i * 777) * 10 ** ERC20(list[i]).decimals();
        }
        _fund(address(this), list, amounts);
        pools.start(id, amounts, 1e24, FAR);
    }

    /// An outer or plain pool whose tokens are shares or plain tokens: 1e23 of each share
    /// (a tenth of an inner pool), a million whole of each plain token.
    function _outerPool(address[] memory list, uint256[] memory weights, uint256 fee) internal {
        uint256 id = _create(list, weights, fee, address(0), 0);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            bool isShare = pools.idOf(list[i]) != 0;
            amounts[i] = isShare ? 1e23 : 1e6 * 10 ** ERC20(list[i]).decimals();
        }
        _startMixed(id, amounts, 1e24);
    }

    /// Each actor and the contract holder get a fifth of every pool's shares; the contract
    /// holder takes the remainder, so the creator keeps none.
    function _shareOut() internal {
        for (uint256 id = 1; id <= POOLS; id++) {
            ERC20 share = ERC20(pools.pool(id).share);
            uint256 each = share.balanceOf(address(this)) / 5;
            for (uint256 index; index < 4; index++) {
                share.transfer(actors[index], each);
            }
            share.transfer(address(sink), share.balanceOf(address(this)));
        }
    }

    function _approveShares() internal {
        address[2] memory inner = [pools.pool(1).share, pools.pool(2).share];
        for (uint256 i; i < 5; i++) {
            address who = i < 4 ? actors[i] : flasher;
            vm.startPrank(who);
            ERC20(inner[0]).approve(address(pools), type(uint256).max);
            ERC20(inner[1]).approve(address(pools), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- N1: solvency

    /// Per token, shares included: everything booked (stored, fees credited by swaps and
    /// donations less everything collected anywhere, the protocol's cut, deferred exits)
    /// never exceeds what the contract holds, and what is credited at least covers it.
    function invariant_solvency() public view {
        for (uint256 t; t < UNI; t++) {
            address token = uni[t];
            uint256 owing = pools.owed(token);
            for (uint256 h; h < everyone.length; h++) {
                owing += pools.deferred(everyone[h], token);
            }
            int256 pots = _potsOf(token);
            int256 booked = int256(owing) + pots;
            assertGe(pots, 0, "collected more than credited");
            assertLe(uint256(booked), ERC20(token).balanceOf(address(pools)), "insolvent");
        }
    }

    /// Stored plus credited fees of the pools that own `token`, less what every pool that
    /// lists it as a fee token has collected.
    function _potsOf(address token) internal view returns (int256 total) {
        for (uint256 id = 1; id <= POOLS; id++) {
            address[] memory own = pools.tokens(id);
            uint256[] memory bal = pools.balances(id);
            for (uint256 k; k < own.length; k++) {
                if (own[k] != token) continue;
                total += int256(bal[k] + handler.swapCredit(id, token));
                total += int256(handler.donated(id, token));
            }
            if (_feeIndexOf(id, token) != type(uint256).max) {
                total -= int256(handler.collected(id, token));
            }
        }
    }

    function _feeIndexOf(uint256 id, address token) internal view returns (uint256) {
        address[] memory list = nested.feeTokens(id);
        for (uint256 k; k < list.length; k++) {
            if (list[k] == token) return k;
        }
        return type(uint256).max;
    }

    // ---------------------------------------------------------------- N0 / N2: no double earning

    /// Everything holders can still collect of a token, plus everything collected, never
    /// exceeds what swaps and donations credited to the pools that own it. A share counted
    /// both in an outer pool and outside it would break this by a unit.
    function invariant_noDoubleEarning() public view {
        for (uint256 t; t < UNI; t++) {
            address token = uni[t];
            uint256 claims;
            uint256 money;
            for (uint256 id = 1; id <= POOLS; id++) {
                claims += _claimsIn(id, token);
                money += _creditIn(id, token);
            }
            assertLe(claims, money, "claims on a token exceed what was credited");
        }
    }

    /// Per inner pool where only one inner pool reaches the token: the outside holders'
    /// claims plus the pass-through claims of the outer pools stay within what that inner
    /// pool credited. T0 (B1 only), T3 (B2 only), T1 and T2 through A2 (B1 only).
    function invariant_passThroughWithinInnerPot() public view {
        int256 t0 = int256(_claimsIn(1, toks[0])) + int256(_claimsIn(3, toks[0]))
            + int256(_claimsIn(4, toks[0])) - int256(_creditIn(4, toks[0]));
        assertLe(t0, int256(_creditIn(1, toks[0])), "T0 over B1's credit");
        uint256 t3 = _claimsIn(2, toks[3]) + _claimsIn(3, toks[3]);
        assertLe(t3, _creditIn(2, toks[3]), "T3 over B2's credit");
        for (uint256 k = 1; k < 3; k++) {
            uint256 viaB1 = _claimsIn(1, toks[k]) + _claimsIn(4, toks[k]);
            assertLe(viaB1, _creditIn(1, toks[k]), "A2 and B1 holders over B1's credit");
        }
    }

    /// What holders of pool `id` can collect of `token` now, plus what they collected.
    function _claimsIn(uint256 id, address token) internal view returns (uint256 total) {
        uint256 at = _feeIndexOf(id, token);
        if (at == type(uint256).max) return 0;
        for (uint256 h; h < everyone.length; h++) {
            total += pools.earned(id, everyone[h])[at];
        }
        total += handler.collected(id, token);
    }

    /// What swaps and released donations credited to pool `id` for its own `token`.
    function _creditIn(uint256 id, address token) internal view returns (uint256) {
        if (_ownIndex(id, token) == type(uint256).max) return 0;
        uint256 added = handler.swapCredit(id, token) + handler.donated(id, token);
        return added - pools.unreleased(id, token);
    }

    function _ownIndex(uint256 id, address token) internal view returns (uint256) {
        address[] memory list = pools.tokens(id);
        for (uint256 k; k < list.length; k++) {
            if (list[k] == token) return k;
        }
        return type(uint256).max;
    }

    // ---------------------------------------------------------------- N6 and supply

    /// The singleton holds no fees as a share holder, and holds enough of every share to
    /// cover what its pools record of it (the N1 sum for a share token).
    function invariant_singletonIsNeverAHolder() public view {
        for (uint256 id = 1; id <= POOLS; id++) {
            uint256[] memory list = pools.earned(id, address(pools));
            for (uint256 k; k < list.length; k++) {
                assertEq(list[k], 0, "earned by the singleton");
            }
            _assertSingletonFeesZero(id);
        }
        for (uint256 id = 1; id <= 2; id++) {
            uint256 held = ERC20(pools.pool(id).share).balanceOf(address(pools));
            assertGe(held, _recorded(id), "singleton holds less of a share than it records");
        }
    }

    /// What pools record of share `id`: stored and unreleased in outer pools, the protocol's
    /// cut and deferred exits.
    function _recorded(uint256 id) internal view returns (uint256 total) {
        address share = pools.pool(id).share;
        total = pools.owed(share);
        for (uint256 h; h < everyone.length; h++) {
            total += pools.deferred(everyone[h], share);
        }
        for (uint256 outer = 3; outer <= POOLS; outer++) {
            uint256 k = _ownIndex(outer, share);
            if (k == type(uint256).max) continue;
            total += pools.balances(outer)[k] + pools.unreleased(outer, share);
        }
    }

    /// Share balances (holders, the singleton) add up to the supply, so a share is never
    /// counted twice, and the supplies match the token.
    function invariant_supply() public view {
        for (uint256 id = 1; id <= POOLS; id++) {
            ERC20 share = ERC20(pools.pool(id).share);
            uint256 supply = pools.totalSupply(id);
            assertEq(supply, share.totalSupply(), "share supply differs");
            uint256 held = share.balanceOf(address(pools));
            for (uint256 h; h < everyone.length; h++) {
                held += share.balanceOf(everyone[h]);
            }
            assertEq(held, supply, "balances do not sum to the supply");
        }
    }

    // ---------------------------------------------------------------- the handler's own checks

    function invariant_handlerChecks() public view {
        assertFalse(handler.isolationBroken(), "an action changed an unrelated pool");
        assertFalse(handler.earnedWrong(), "earned moved against the rules");
        assertFalse(handler.netMismatch(), "net settlement moved the wrong amounts");
        assertFalse(handler.bookMismatch(), "stored balances differ from the fee rule");
        assertFalse(handler.feeOff(), "an exact-out fee is off its rate");
        assertFalse(handler.owedWrong(), "the protocol's cut is wrong");
        assertFalse(handler.collectWrong(), "collect differs from the earned view");
        assertFalse(handler.claimWrong(), "claim paid the wrong amount");
        assertFalse(handler.protocolWrong(), "payProtocol paid the wrong amount");
        assertFalse(handler.joinExitWrong(), "join or exit moved other than the preview");
        assertFalse(handler.dustMoved(), "a direct transfer changed the books");
        assertFalse(handler.lockStuck(), "the lock was left set");
        assertFalse(handler.orderBroken(), "the inner-after-share rule differs from the model");
        assertFalse(handler.singletonReceived(), "a share reached the singleton");
        assertFalse(handler.flashProfit(), "a flash join out-earned its inner shares");
        assertEq(handler.unexpectedReverts(), 0, vm.toString(handler.lastUnexpected()));
    }

    // ---------------------------------------------------------------- the ledger has teeth

    /// After swaps and donations on the inner pools the claims on each inner token are
    /// nearly all of what was credited: whatever is left is rounding. So a claim counted
    /// twice (outside and through an outer pool) would show as an excess, and a claim lost
    /// would show as a shortfall, in `invariant_noDoubleEarning`.
    function testLedgerIsTight() public {
        for (uint256 i; i < 6; i++) {
            handler.swapSingle(0, 1e30 + i * 7, true);
            handler.swapSingle(1, 3e29 + i, true);
            handler.swapMixed(i, 1e30, 0);
            handler.donate(0, 1e28);
            handler.warp(3, 5);
        }
        vm.warp(block.timestamp + 2 days);
        uint256 credited;
        for (uint256 t; t < 4; t++) {
            uint256 claims;
            uint256 money;
            for (uint256 id = 1; id <= POOLS; id++) {
                claims += _claimsIn(id, uni[t]);
                money += _creditIn(id, uni[t]);
            }
            if (money == 0) continue;
            credited++;
            assertLe(claims, money, "claims over credit");
            assertGe(claims * 1000, money * 999, "claims fall short of credit");
        }
        assertGe(credited, 2, "fees were credited on too few tokens");
    }

    // ---------------------------------------------------------------- after a run

    /// The stronger form of N1: every holder collects every fee token of every pool and
    /// exits fully, outer pools first, on a snapshot, and nothing reverts for want of tokens.
    function afterInvariant() public {
        _writeStats();
        uint256 snap = vm.snapshotState();
        vm.warp(block.timestamp + 3 days);
        _drain();
        _assertBacked();
        vm.revertToState(snap);
    }

    function _drain() internal {
        address[] memory who = new address[](7);
        for (uint256 i; i < 4; i++) {
            who[i] = actors[i];
        }
        who[4] = address(sink);
        who[5] = flasher;
        who[6] = address(this);
        for (uint256 i; i < who.length; i++) {
            _drainOne(who[i]);
        }
        _drainOne(pools.protocol());
    }

    function _drainOne(address who) internal {
        uint8[5] memory order = [3, 4, 5, 1, 2];
        for (uint256 i; i < 5; i++) {
            _try(who, abi.encodeCall(pools.collect, (order[i], nested.feeTokens(order[i]))));
        }
        for (uint256 i; i < 5; i++) {
            uint256 held = ERC20(pools.pool(order[i]).share).balanceOf(who);
            if (held == 0) continue;
            bytes memory data = abi.encodeCall(
                pools.exit,
                (order[i], held, new uint256[](pools.tokens(order[i]).length), _none(), FAR)
            );
            _try(who, data);
        }
        for (uint256 i; i < 5; i++) {
            _try(who, abi.encodeCall(pools.collect, (order[i], nested.feeTokens(order[i]))));
        }
        for (uint256 t; t < UNI; t++) {
            _try(who, abi.encodeWithSignature("claim(address)", uni[t]));
        }
    }

    function _try(address who, bytes memory data) internal {
        bool ok;
        if (who == address(sink)) {
            try sink.exec(address(pools), data) {
                ok = true;
            } catch { }
        } else {
            vm.prank(who);
            (ok,) = address(pools).call(data);
        }
        assertTrue(ok, string.concat("drain call failed for ", vm.toString(who)));
    }

    /// With every holder gone but DEAD, the contract still holds each token's protocol cut
    /// and the remaining stored balances.
    function _assertBacked() internal view {
        for (uint256 t; t < UNI; t++) {
            address token = uni[t];
            uint256 need = pools.owed(token);
            for (uint256 id = 1; id <= POOLS; id++) {
                uint256 k = _ownIndex(id, token);
                if (k != type(uint256).max) need += pools.balances(id)[k];
            }
            assertGe(ERC20(token).balanceOf(address(pools)), need, "drained below the books");
        }
    }

    function _writeStats() internal {
        if (!vm.envOr("INV_STATS", false)) return;
        string[19] memory names = [
            "join",
            "exit",
            "exitDeferring",
            "swapSingle",
            "swapSplit",
            "swapChain",
            "swapCycle",
            "swapMixed",
            "donate",
            "collect",
            "transfer",
            "transferFrom",
            "claim",
            "payProtocol",
            "warp",
            "dust",
            "flashJoin",
            "negOrder",
            "negSingleton"
        ];
        for (uint256 i; i < names.length; i++) {
            vm.writeLine(
                STATS,
                string.concat(
                    "STAT ",
                    names[i],
                    " ",
                    vm.toString(handler.calls(i)),
                    " ",
                    vm.toString(handler.reverts(i)),
                    " ",
                    vm.toString(handler.skips(i))
                )
            );
        }
        _writeVolume();
    }

    function _writeVolume() internal {
        string memory line = string.concat(
            "STAT shareSwapSteps ",
            vm.toString(handler.shareSwaps()),
            " 0 0\n",
            "STAT mixedBeforeShare ",
            vm.toString(handler.mixedBeforeShare()),
            " 0 0\n",
            "STAT chainedViaShare ",
            vm.toString(handler.chainedViaShare()),
            " 0 0\n",
            "STAT passThroughCollects ",
            vm.toString(handler.passCollects()),
            " 0 0\n"
        );
        vm.writeLine(STATS, line);
        line = string.concat(
            "STAT closedCycles ",
            vm.toString(handler.closedCycles()),
            " 0 0\n",
            "STAT innerJoinsForOuter ",
            vm.toString(handler.holdersJoinedInner()),
            " 0 0\n",
            "STAT flashRuns ",
            vm.toString(handler.flashRuns()),
            " 0 0"
        );
        vm.writeLine(STATS, line);
    }
}
