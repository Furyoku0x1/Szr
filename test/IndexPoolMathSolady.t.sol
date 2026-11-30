// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @dev The simulator's port of solady's `lnWad`, `expWad` and `powWad`
/// (`tools/index_pool_sim.py`), which the Lean proof in `proofs/` reasons about, held to the
/// real library: every vector's recorded output must be exactly what solady returns. The
/// vectors cover the pool's base range, the edges where each function's range reduction
/// changes step, and random points; inputs solady refuses are left out of the fixture.
/// Regenerate with `python3 tools/index_pool_sim.py solady 10000`.
contract IndexPoolMathSoladyTest is Test {
    string internal constant PATH = "test/fixtures/index-pool-solady.json";

    function testLnWadMatchesThePort() public view {
        string memory json = vm.readFile(PATH);
        int256[] memory x = vm.parseJsonIntArray(json, ".lnWad.x");
        int256[] memory result = vm.parseJsonIntArray(json, ".lnWad.result");
        assertEq(x.length, result.length, "one result per input");
        assertGt(x.length, 0, "some vectors");
        for (uint256 k; k < x.length; k++) {
            assertEq(FixedPointMathLib.lnWad(x[k]), result[k], vm.toString(x[k]));
        }
    }

    function testExpWadMatchesThePort() public view {
        string memory json = vm.readFile(PATH);
        int256[] memory x = vm.parseJsonIntArray(json, ".expWad.x");
        int256[] memory result = vm.parseJsonIntArray(json, ".expWad.result");
        assertEq(x.length, result.length, "one result per input");
        assertGt(x.length, 0, "some vectors");
        for (uint256 k; k < x.length; k++) {
            assertEq(FixedPointMathLib.expWad(x[k]), result[k], vm.toString(x[k]));
        }
    }

    /// `mid` is `lnWad(x) * y / 1e18`, the exponent `powWad` hands to `expWad`.
    function testPowWadMatchesThePort() public view {
        string memory json = vm.readFile(PATH);
        int256[] memory x = vm.parseJsonIntArray(json, ".powWad.x");
        int256[] memory y = vm.parseJsonIntArray(json, ".powWad.y");
        int256[] memory mid = vm.parseJsonIntArray(json, ".powWad.mid");
        int256[] memory result = vm.parseJsonIntArray(json, ".powWad.result");
        assertEq(x.length, y.length, "one exponent per base");
        assertEq(x.length, mid.length, "one exponent product per base");
        assertEq(x.length, result.length, "one result per base");
        assertGt(x.length, 0, "some vectors");
        for (uint256 k; k < x.length; k++) {
            assertEq(FixedPointMathLib.lnWad(x[k]) * y[k] / 1e18, mid[k], "lnWad(x) * y / 1e18");
            assertEq(FixedPointMathLib.powWad(x[k], y[k]), result[k], vm.toString(x[k]));
        }
    }
}
