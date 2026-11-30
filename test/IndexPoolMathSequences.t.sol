// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, section B: the simulator in
/// `tools/index_pool_sim.py` is exact. Each recorded sequence is replayed on a real pool,
/// and after every op (swaps both ways, joins, exits, donations, time) the pool's balances,
/// the protocol's cut and the share supply must be what the simulator computed, and every
/// op the simulator refused must revert. Regenerate with
/// `python3 tools/index_pool_sim.py sequences 300`.
contract IndexPoolMathSequencesTest is Test {
    uint256 internal constant START = 1_700_000_000;
    uint256 internal constant SWAP_IN = 0;
    uint256 internal constant SWAP_OUT = 1;
    uint256 internal constant JOIN = 2;
    uint256 internal constant EXIT = 3;
    uint256 internal constant DONATE = 4;

    struct Data {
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
    }

    /// Where a sequence's numbers begin in the flat columns.
    struct Cursor {
        uint256 token;
        uint256 op;
        uint256 view_;
    }

    /// The 300 sequences in ten parts, each well under a block's gas.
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

    function _replayRange(uint256 part) internal {
        Data memory data = _load();
        uint256 per = (data.tokens.length + 9) / 10;
        Cursor memory at;
        uint256 checked;
        uint256 expected;
        for (uint256 sequence; sequence < data.tokens.length; sequence++) {
            bool mine = sequence / per == part;
            if (mine) {
                checked += _replay(data, sequence, at);
                expected += data.ops[sequence];
            }
            if (!mine) _skip(data, sequence, at);
            at.token += data.tokens[sequence];
        }
        assertEq(checked, expected, "every op replayed");
        assertGt(checked, 0, "some ops");
    }

    /// Moves the cursor past a sequence this part does not replay.
    function _skip(Data memory data, uint256 sequence, Cursor memory at) internal pure {
        at.op += data.ops[sequence];
        at.view_ += data.ops[sequence] * data.tokens[sequence];
    }

    function _load() internal view returns (Data memory data) {
        string memory json = vm.readFile("test/fixtures/index-pool-sequences.json");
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
    }

    function _replay(Data memory data, uint256 sequence, Cursor memory at)
        internal
        returns (uint256 checked)
    {
        vm.warp(START);
        (IndexPool pool, address[] memory list) = _pool(data, sequence, at.token);
        for (uint256 step; step < data.ops[sequence]; step++) {
            bool ok = _op(pool, list, data, at.op);
            assertEq(ok, data.ok[at.op] == 1, "refused as the simulator refused");
            _assertViews(pool, list, data, at);
            at.op++;
            checked++;
        }
    }

    /// Tokens at ascending addresses, so the pool's order is the fixture's, and the pool.
    function _pool(Data memory data, uint256 sequence, uint256 first)
        internal
        returns (IndexPool pool, address[] memory list)
    {
        uint256 count = data.tokens[sequence];
        list = new address[](count);
        uint256[] memory weights = new uint256[](count);
        uint256[] memory amounts = new uint256[](count);
        for (uint256 k; k < count; k++) {
            list[k] = address(uint160(0x10000 + sequence * 16 + k));
            deployCodeTo(
                "IndexWorld.sol:IndexToken",
                abi.encode(uint8(data.decimals[first + k])),
                list[k]
            );
            IndexToken(list[k]).mint(address(this), 1e60);
            weights[k] = data.weights[first + k];
            amounts[k] = data.start[first + k];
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
            IndexToken(list[k]).approve(address(pool), type(uint256).max);
        }
        pool.start(amounts, data.shares[sequence], type(uint256).max);
    }

    /// Runs one op; true if it went through.
    function _op(IndexPool pool, address[] memory list, Data memory data, uint256 at)
        internal
        returns (bool)
    {
        uint256 kind = data.kind[at];
        uint256 amount = data.amount[at];
        if (kind <= SWAP_OUT) return _swap(pool, list, data, at);
        if (kind == JOIN) {
            try pool.join(amount, _maxes(list.length), type(uint256).max) {
                return true;
            } catch {
                return false;
            }
        }
        if (kind == EXIT) {
            try pool.exit(
                amount, new uint256[](list.length), new address[](0), type(uint256).max
            ) {
                return true;
            } catch {
                return false;
            }
        }
        if (kind == DONATE) {
            try pool.donate(list[data.i[at]], amount) {
                return true;
            } catch {
                return false;
            }
        }
        vm.warp(block.timestamp + amount);
        return true;
    }

    function _swap(IndexPool pool, address[] memory list, Data memory data, uint256 at)
        internal
        returns (bool)
    {
        bool exactIn = data.kind[at] == SWAP_IN;
        uint256 limit = exactIn ? 0 : type(uint256).max;
        try pool.swap(
            list[data.i[at]],
            list[data.o[at]],
            data.amount[at],
            exactIn,
            limit,
            address(this),
            type(uint256).max
        ) returns (
            uint256 amountIn, uint256 amountOut
        ) {
            assertEq(amountIn, data.amountIn[at], "amount in");
            assertEq(amountOut, data.amountOut[at], "amount out");
            return true;
        } catch {
            return false;
        }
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
        }
        assertEq(pool.totalSupply(), data.supply[at.op], "supply");
        at.view_ += list.length;
    }

    function _maxes(uint256 count) internal pure returns (uint256[] memory list) {
        list = new uint256[](count);
        for (uint256 k; k < count; k++) {
            list[k] = type(uint256).max;
        }
    }
}
