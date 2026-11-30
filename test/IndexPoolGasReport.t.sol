// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// Makes the same swap twice inside one call, so the second runs on storage the first has
/// already touched, as a second swap in the same transaction would.
contract GasPairProbe {
    function twice(
        IndexPool pool,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bool exactIn
    ) external returns (uint256 first, uint256 second) {
        uint256 limit = exactIn ? 0 : type(uint256).max;
        uint256 before = gasleft();
        pool.swap(tokenIn, tokenOut, amount, exactIn, limit, address(this), type(uint256).max);
        first = before - gasleft();
        before = gasleft();
        pool.swap(tokenIn, tokenOut, amount, exactIn, limit, address(this), type(uint256).max);
        second = before - gasleft();
    }
}

/// @dev A log-only gas report for pools with no hook.
///
/// This repo's Foundry runs with `isolate = true` (see `forge config`), so every top-level
/// call from the test is its own transaction with fresh access lists: the pool's and the
/// tokens' storage starts cold whatever the test did before. Single figures are
/// `vm.lastFrameGas().gasTotalUsed` for that transaction (the call to the pool, or to the
/// factory for `create`), which under isolation includes the 21,000 base cost and calldata,
/// and is before refunds. They include the mock tokens' transfers and every call the pool
/// makes.
///
/// The "pair" figures come from `GasPairProbe`, two swaps inside one call, measured with
/// `gasleft()` around each: the first is the first touch in its transaction (cold), the
/// second runs on what the first warmed. They exclude the base cost and calldata, and
/// include the probe's CALL into the pool (2,600 for the first, 100 for the second).
///
/// Only loose ceilings are asserted, so the test fails if something balloons.
contract IndexPoolGasReportTest is IndexWorld {
    uint256 internal constant SWAP_CEILING = 400_000;
    uint256 internal constant SHARES_CEILING = 1_200_000;
    uint256 internal constant CREATE_CEILING = 8_000_000;

    IndexPool internal pool;
    address[] internal list;
    string internal label;
    GasPairProbe internal probe;

    function testGasReportWithoutAHook() public {
        probe = new GasPairProbe();
        uint256[] memory three = new uint256[](3);
        three[0] = 4e17;
        three[1] = 3e17;
        three[2] = 3e17;
        uint8[] memory mixed3 = new uint8[](3);
        mixed3[0] = 6;
        mixed3[1] = 8;
        mixed3[2] = 18;
        uint256[] memory heavy = new uint256[](8);
        heavy[0] = 93e16;
        for (uint256 index = 1; index < 8; index++) {
            heavy[index] = 1e16;
        }
        _report("2 tokens 50/50, 6 and 18 decimals", _pair(6, 18), _equal(2));
        _report("2 tokens 80/20, 18 decimals", _same(18, 2), _weights(8e17, 2e17));
        _report("3 tokens 40/30/30, 6/8/18 decimals", mixed3, three);
        _report("8 tokens equal, 18 decimals", _same(18, 8), _equal(8));
        _report("8 tokens 93/1x7, 18 decimals", _same(18, 8), heavy);
    }

    /// One row per token count, 2 to 8, all tokens 18 decimals. Equal weights give every
    /// column but the last four; the remainder of 1e18 / n goes to token 0. The last four
    /// columns are a pool weighted 3:1:1:..., token 0 into token 1, so the exponent is about
    /// 3 one way and 1/3 the other and the swap takes the general power path.
    function testGasByTokenCount() public {
        console2.log(
            "n | create | start | in first | in later | out first | out later | join | exit"
            " | donate | quoteSwap | balances | growthIndex | previewJoin"
            " | 3:1 in first | 3:1 in later | 3:1 out first | 3:1 out later"
        );
        for (uint256 n = 2; n <= 8; n++) {
            string memory row = string.concat(vm.toString(n), _equalRow(n));
            console2.log(string.concat(row, _unequalRow(n)));
        }
    }

    function _start(uint256 n, uint256[] memory weights) internal returns (string memory row) {
        label = string.concat("n=", vm.toString(n));
        list = _tokens(_same(18, n));
        pool = IndexPool(factory.create("Index", "IDX", list, weights, FEE, address(0), 0));
        row = _cell(CREATE_CEILING);
        uint256[] memory amounts = new uint256[](n);
        for (uint256 index; index < n; index++) {
            amounts[index] = 1e24;
        }
        _fund(address(this), pool, amounts);
        _fundAll(address(this), pool, 1e40);
        pool.start(amounts, 1e24, FAR);
        row = string.concat(row, _cell(CREATE_CEILING));
    }

    /// Exact-in first and later in one window, then exact-out first and later in the next.
    function _swapCells() internal returns (string memory row) {
        _swap(pool, list[0], list[1], 1e18, true);
        row = _cell(SWAP_CEILING);
        _swap(pool, list[0], list[1], 1e18, true);
        row = string.concat(row, _cell(SWAP_CEILING));
        vm.warp(block.timestamp + 1 days);
        _swap(pool, list[0], list[1], 1e18, false);
        row = string.concat(row, _cell(SWAP_CEILING));
        _swap(pool, list[0], list[1], 1e18, false);
        row = string.concat(row, _cell(SWAP_CEILING));
    }

    function _equalRow(uint256 n) internal returns (string memory row) {
        uint256[] memory weights = new uint256[](n);
        for (uint256 index; index < n; index++) {
            weights[index] = 1e18 / n;
        }
        weights[0] += 1e18 - (1e18 / n) * n;
        row = string.concat(_start(n, weights), _swapCells());
        pool.join(1e21, _maxes(n), FAR);
        row = string.concat(row, _cell(SHARES_CEILING));
        pool.exit(1e21, _zeros(n), _none(), FAR);
        row = string.concat(row, _cell(SHARES_CEILING));
        pool.donate(list[0], 1e20);
        row = string.concat(row, _cell(SWAP_CEILING));
        pool.quoteSwap(list[0], list[1], 1e18, true);
        row = string.concat(row, _cell(SWAP_CEILING));
        pool.balances();
        row = string.concat(row, _cell(SWAP_CEILING));
        pool.growthIndex();
        row = string.concat(row, _cell(SWAP_CEILING));
        pool.previewJoin(1e21);
        row = string.concat(row, _cell(SWAP_CEILING));
    }

    function _unequalRow(uint256 n) internal returns (string memory) {
        uint256[] memory weights = new uint256[](n);
        uint256 unit = 1e18 / (n + 2);
        for (uint256 index; index < n; index++) {
            weights[index] = unit;
        }
        weights[0] = 1e18 - unit * (n - 1);
        _start(n, weights);
        return _swapCells();
    }

    function _cell(uint256 ceiling) internal view returns (string memory) {
        uint256 used = vm.lastFrameGas().gasTotalUsed;
        assertLt(used, ceiling, label);
        return string.concat(" | ", vm.toString(used));
    }

    function _report(string memory name, uint8[] memory places, uint256[] memory weights)
        internal
    {
        label = name;
        console2.log("");
        console2.log("==", name);
        list = _tokens(places);
        pool = IndexPool(factory.create("Index", "IDX", list, weights, FEE, address(0), 0));
        _log("create (factory call, deploys the pool)", CREATE_CEILING);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 index; index < list.length; index++) {
            amounts[index] = 1e6 * 10 ** _decimals(list[index]);
        }
        _fund(address(this), pool, amounts);
        _fundAll(address(this), pool, 1e40);
        _fundAll(address(probe), pool, 1e40);
        pool.start(amounts, 1e24, FAR);
        _log("start", CREATE_CEILING);
        _window();
        _swaps();
        _shares();
        _donations();
        _views();
    }

    /// The first swap of a 24-hour window records both tokens' levels; a later one does not.
    function _window() internal {
        uint256 unit = 10 ** _decimals(list[0]);
        _swap(pool, list[0], list[1], unit, true);
        _log("swap exact-in, first in its outflow window", SWAP_CEILING);
        _swap(pool, list[0], list[1], unit, true);
        _log("swap exact-in, later in the same window", SWAP_CEILING);
        vm.warp(block.timestamp + 1 days);
        _swap(pool, list[0], list[1], unit, true);
        _log("swap exact-in, first in the next window", SWAP_CEILING);
    }

    /// Two swaps in one transaction, both levels already recorded this window.
    function _swaps() internal {
        uint256 inUnit = 10 ** _decimals(list[0]);
        uint256 outUnit = 10 ** _decimals(list[1]);
        (uint256 first, uint256 second) = probe.twice(pool, list[0], list[1], inUnit, true);
        _pairLog("pair exact-in, first (cold)", first);
        _pairLog("pair exact-in, second (warm)", second);
        (first, second) = probe.twice(pool, list[0], list[1], outUnit, false);
        _pairLog("pair exact-out, first (cold)", first);
        _pairLog("pair exact-out, second (warm)", second);
        _swap(pool, list[0], list[1], outUnit, false);
        _log("swap exact-out", SWAP_CEILING);
    }

    function _shares() internal {
        uint256 count = list.length;
        pool.join(1e21, _maxes(count), FAR);
        _log("join", SHARES_CEILING);
        pool.exit(1e21, _zeros(count), _none(), FAR);
        _log("exit", SHARES_CEILING);
        address[] memory deferring = new address[](1);
        deferring[0] = list[0];
        pool.exit(1e21, _zeros(count), deferring, FAR);
        _log("exit deferring one token", SHARES_CEILING);
        pool.claim(list[0]);
        _log("claim the deferred token", SWAP_CEILING);
    }

    function _donations() internal {
        uint256 unit = 10 ** _decimals(list[0]);
        pool.donate(list[0], 100 * unit);
        _log("donate, first (no release running)", SWAP_CEILING);
        vm.warp(block.timestamp + 1 hours);
        pool.donate(list[0], 100 * unit);
        _log("donate, onto a release in progress", SWAP_CEILING);
        vm.warp(block.timestamp + 1 hours);
        _swap(pool, list[0], list[1], unit, true);
        _log("swap exact-in releasing a pending donation", SWAP_CEILING);
        _swap(pool, list[0], list[1], unit, true);
        _log("swap exact-in, same second, nothing to release", SWAP_CEILING);
        pool.payProtocol(list[0]);
        _log("payProtocol", SWAP_CEILING);
    }

    function _views() internal view {
        pool.quoteSwap(list[0], list[1], 10 ** _decimals(list[0]), true);
        _log("quoteSwap", SWAP_CEILING);
        pool.balances();
        _log("balances", SWAP_CEILING);
        pool.growthIndex();
        _log("growthIndex", SWAP_CEILING);
        pool.previewJoin(1e21);
        _log("previewJoin", SWAP_CEILING);
    }

    function _log(string memory what, uint256 ceiling) internal view {
        uint256 used = vm.lastFrameGas().gasTotalUsed;
        console2.log(what, used);
        assertLt(used, ceiling, string.concat(label, ": ", what));
    }

    function _pairLog(string memory what, uint256 used) internal view {
        console2.log(what, used);
        assertLt(used, SWAP_CEILING, string.concat(label, ": ", what));
    }

    function _decimals(address token) internal view returns (uint256) {
        return IndexToken(token).decimals();
    }
}
