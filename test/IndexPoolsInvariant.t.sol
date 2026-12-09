// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";
import { IndexPoolsHandler } from "./utils/IndexPoolsHandler.sol";
import { IndexPoolsSink } from "./utils/IndexPoolsHandlerBase.sol";

/// @dev Invariant suite for `IndexPools` on four pools that share five tokens: pools 1 and 2
/// both trade tokens 0 and 1 (different weights and fee), pool 3 holds 0, 2 and 3, and pool 4
/// holds 1, 2, 3 and 4. Tokens have 6, 18, 8, 12 and 2 decimals (in that order before they
/// are sorted by address). Spec "Invariants" 1, 2, 4, 7, 8 and 9, plus the supply, minimum
/// and lock checks. The handler (`IndexPoolsHandler`) bounds its inputs and counts refusals.
contract IndexPoolsInvariantTest is IndexPoolsWorld {
    uint256 internal constant POOLS = 4;
    uint256 internal constant FUNDS = 1e34;
    string internal constant STATS = "test/data/inv-stats.txt";

    IndexPoolsHandler internal handler;
    IndexPoolsSink internal sink;
    address[] internal toks;
    address[] internal actors;
    address[] internal holders;

    function setUp() public override {
        super.setUp();
        uint8[] memory places = new uint8[](5);
        places[0] = 6;
        places[1] = 18;
        places[2] = 8;
        places[3] = 12;
        places[4] = 2;
        toks = _tokens(places);
        sink = new IndexPoolsSink();
        for (uint256 index; index < 4; index++) {
            address actor = makeAddr(string.concat("actor", vm.toString(index)));
            actors.push(actor);
            _fundAll(actor, toks, FUNDS);
        }
        _makePools();
        _shareOut();
        handler = new IndexPoolsHandler(pools, toks, actors, sink);
        vm.warp(1_700_000_000);
        targetContract(address(handler));
        for (uint256 index; index < handler.holderCount(); index++) {
            holders.push(handler.holderAt(index));
        }
    }

    function _makePools() internal {
        _newPool(_picks(0, 1, 9, 9), _weights(6e17, 4e17), 3e15, 1e6, 1_013);
        _newPool(_picks(0, 1, 9, 9), _weights(3e17, 7e17), 2e16, 9e5, 777);
        uint256[] memory three = new uint256[](3);
        three[0] = 4e17;
        three[1] = 3e17;
        three[2] = 3e17;
        _newPool(_picks(0, 2, 3, 9), three, 1e15, 12e5, 31);
        uint256[] memory four = new uint256[](4);
        four[0] = 1e17;
        four[1] = 2e17;
        four[2] = 3e17;
        four[3] = 4e17;
        _newPool(_picks(1, 2, 3, 4), four, 5e15, 8e5, 4_001);
    }

    function _newPool(
        address[] memory list,
        uint256[] memory weights,
        uint256 fee,
        uint256 unit,
        uint256 step
    ) internal {
        uint256 id = _create(list, weights, fee, address(0), 0);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 index; index < amounts.length; index++) {
            amounts[index] = _startAmount(list[index], unit + index * step);
        }
        _fund(address(this), list, amounts);
        pools.start(id, amounts, _startShares(), FAR);
    }

    /// `units` whole tokens: a million of each, the pools' usual depth.
    function _startAmount(address token, uint256 units)
        internal
        view
        virtual
        returns (uint256)
    {
        return units * 10 ** ERC20(token).decimals();
    }

    function _startShares() internal pure virtual returns (uint256) {
        return 1e24;
    }

    /// Up to four tokens by index into the sorted list; an index above 4 ends the list.
    function _picks(uint256 a, uint256 b, uint256 c, uint256 d)
        internal
        view
        returns (address[] memory list)
    {
        uint256 count = d <= 4 ? 4 : c <= 4 ? 3 : 2;
        list = new address[](count);
        list[0] = toks[a];
        list[1] = toks[b];
        if (count > 2) list[2] = toks[c];
        if (count > 3) list[3] = toks[d];
    }

    /// Gives every holder a fifth of the creator's shares, so nobody else holds any.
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

    // ---------------------------------------------------------------- 1: solvency

    /// Per token: stored, unreleased and uncollected fees of every pool holding it, plus the
    /// protocol's cut and every deferred exit, never exceed what the contract holds. Every
    /// term is an exact booked amount, so with the tokens sent straight in the two are equal.
    function invariant_solvency() public view {
        for (uint256 t; t < toks.length; t++) {
            address token = toks[t];
            uint256 owing = pools.owed(token);
            for (uint256 h; h < holders.length; h++) {
                owing += pools.deferred(holders[h], token);
            }
            for (uint256 id = 1; id <= POOLS; id++) {
                owing += _poolClaims(id, token);
            }
            uint256 balance = ERC20(token).balanceOf(address(pools));
            assertLe(owing, balance, "insolvent");
            assertEq(owing + handler.dusted(token), balance, "balance not fully accounted");
        }
    }

    /// The protocol's cut and the deferred exits match the handler's own tally.
    function invariant_ownedFiguresMatchGhosts() public view {
        for (uint256 t; t < toks.length; t++) {
            address token = toks[t];
            assertEq(pools.owed(token), handler.owedGhost(token), "owed differs");
            uint256 deferredSum;
            for (uint256 h; h < holders.length; h++) {
                deferredSum += pools.deferred(holders[h], token);
            }
            assertEq(deferredSum, handler.deferredGhost(token), "deferred differs");
        }
    }

    function _poolClaims(uint256 id, address token) internal view returns (uint256 total) {
        address[] memory list = pools.tokens(id);
        for (uint256 k; k < list.length; k++) {
            if (list[k] != token) continue;
            total += pools.balances(id)[k] + pools.unreleased(id, token);
            total += _credited(id, token) - handler.collected(id, token);
        }
    }

    /// Swap fees less the cut, plus donations released so far.
    function _credited(uint256 id, address token) internal view returns (uint256) {
        uint256 added = handler.swapCredit(id, token) + handler.donated(id, token);
        return added - pools.unreleased(id, token);
    }

    // ---------------------------------------------------------------- 8: fees

    /// No more can be collected than was credited and not yet collected, and the shortfall
    /// is rounding only: under one wei for each action's settling of each holder.
    function invariant_feesNeverOverCommitted() public view {
        uint256 slack = (handler.totalCalls() + 1) * 16;
        for (uint256 id = 1; id <= POOLS; id++) {
            address[] memory list = pools.tokens(id);
            uint256[] memory sums = new uint256[](list.length);
            for (uint256 h; h < holders.length; h++) {
                uint256[] memory due = pools.earned(id, holders[h]);
                for (uint256 k; k < list.length; k++) {
                    sums[k] += due[k];
                }
            }
            for (uint256 k; k < list.length; k++) {
                uint256 credited = _credited(id, list[k]);
                uint256 open = credited - handler.collected(id, list[k]);
                assertLe(sums[k], open, "earned over what was credited");
                assertLe(open - sums[k], slack, "credited fees lost beyond rounding");
            }
        }
    }

    // ---------------------------------------------------------------- shares and balances

    function invariant_supplyAndMinimums() public view {
        for (uint256 id = 1; id <= POOLS; id++) {
            ERC20 share = ERC20(pools.pool(id).share);
            uint256 supply = pools.totalSupply(id);
            assertEq(supply, share.totalSupply(), "share supply differs");
            assertGe(supply, pools.DEAD_SHARES(), "supply below the dead shares");
            uint256 held;
            for (uint256 h; h < holders.length; h++) {
                held += share.balanceOf(holders[h]);
            }
            assertEq(held, supply, "balances do not sum to the supply");
            _checkMinimums(id);
        }
    }

    function _checkMinimums(uint256 id) internal view {
        address[] memory list = pools.tokens(id);
        uint256[] memory bal = pools.balances(id);
        for (uint256 k; k < list.length; k++) {
            uint256 scale = 10 ** (18 - ERC20(list[k]).decimals());
            uint256 least = scale >= 1e6 ? 1 : 1e6 / scale;
            assertGe(bal[k], least, "stored below the minimum");
        }
    }

    // ---------------------------------------------------------------- the handler's own checks

    /// 2 isolation, 4 value function, 7 net settlement, 9 transfers, and that nothing but a
    /// refused swap ever reverted, that fees match the contract's books to the wei and that
    /// the lock is never left set.
    function invariant_handlerChecks() public view {
        assertFalse(handler.isolationBroken(), "an action changed another pool");
        assertFalse(handler.earnedWrong(), "earned moved against the rules");
        assertFalse(handler.valueFell(), "a swap lowered the value function");
        assertFalse(handler.perShareFell(), "join or exit lowered value per share");
        assertFalse(handler.netMismatch(), "net settlement moved the wrong amounts");
        assertFalse(handler.bookMismatch(), "stored balances differ from the fee rule");
        assertFalse(handler.feeOff(), "an exact-out fee is off its rate");
        assertFalse(handler.owedWrong(), "the protocol's cut is wrong");
        assertFalse(handler.collectWrong(), "collect paid the wrong amount");
        assertFalse(handler.claimWrong(), "claim paid the wrong amount");
        assertFalse(handler.protocolWrong(), "payProtocol paid the wrong amount");
        assertFalse(handler.joinExitWrong(), "join or exit moved other than the preview");
        assertFalse(handler.dustMoved(), "a direct transfer changed the books");
        assertFalse(handler.lockStuck(), "the lock was left set");
        assertEq(handler.unexpectedReverts(), 0, vm.toString(handler.lastUnexpected()));
    }

    /// How much of each run each action got, so a run of refusals alone is visible.
    function afterInvariant() public {
        if (!vm.envOr("INV_STATS", false)) return;
        string[15] memory names = [
            "join",
            "exit",
            "exitDeferring",
            "swapSingle",
            "swapSplit",
            "swapChain",
            "swapCycle",
            "donate",
            "collect",
            "transfer",
            "transferFrom",
            "claim",
            "payProtocol",
            "warp",
            "dust"
        ];
        vm.writeLine(
            STATS,
            string.concat("STAT closedCycles ", vm.toString(handler.closedCycles()), " 0 0")
        );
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
    }
}

/// The same suite on pools started at the least a start allows (a thousand times the minimum
/// of each token, 1e12 shares), where rounding and the minimum balance are never far off.
contract IndexPoolsDustInvariantTest is IndexPoolsInvariantTest {
    function _startAmount(address token, uint256 units)
        internal
        view
        override
        returns (uint256)
    {
        uint256 scale = 10 ** (18 - ERC20(token).decimals());
        uint256 least = scale >= 1e6 ? 1 : 1e6 / scale;
        return 1000 * least * (1 + units % 3);
    }

    function _startShares() internal pure override returns (uint256) {
        return 1e12;
    }
}
