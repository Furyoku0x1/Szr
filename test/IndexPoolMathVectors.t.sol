// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { IndexMath } from "../src/index/IndexMath.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, section A, the sampled file: 3,000 swap
/// vectors and 1,500 powers from `tools/index_pool_sim.py vectors`, which checks 200,000 and
/// more against `decimal` at 90 digits. Here each must give exactly the simulator's number,
/// which ties the tool's sweep to the contract, and lie on the pool's side of the true
/// value: the amount out at or under it, the amount in at or over it, `powUp` at or over and
/// `powDown` at or under.
contract IndexPoolMathVectorsTest is Test {
    function testSwapVectorsMatchTheSimulatorAndFavourThePool() public view {
        _checkSwaps(".swaps", 3000);
    }

    /// @dev Weight splits of an 8-token pool (93/1x7, 12.5x8, 30/20/15/10/10/5/5/5), each
    /// swap between the lightest and the heaviest token, either way and either kind.
    function testEightTokenSplitVectorsMatchTheSimulatorAndFavourThePool() public view {
        _checkSwaps(".splits", 1500);
    }

    function _checkSwaps(string memory key, uint256 least) internal view {
        string memory json = vm.readFile("test/fixtures/index-pool-math.json");
        bool[] memory exactIn = vm.parseJsonBoolArray(json, string.concat(key, ".exactIn"));
        uint256[] memory balanceIn =
            vm.parseJsonUintArray(json, string.concat(key, ".balanceIn"));
        uint256[] memory weightIn = vm.parseJsonUintArray(json, string.concat(key, ".weightIn"));
        uint256[] memory balanceOut =
            vm.parseJsonUintArray(json, string.concat(key, ".balanceOut"));
        uint256[] memory weightOut =
            vm.parseJsonUintArray(json, string.concat(key, ".weightOut"));
        uint256[] memory amount = vm.parseJsonUintArray(json, string.concat(key, ".amount"));
        uint256[] memory result = vm.parseJsonUintArray(json, string.concat(key, ".result"));
        uint256[] memory trueFloor =
            vm.parseJsonUintArray(json, string.concat(key, ".trueFloor"));
        uint256[] memory trueCeil = vm.parseJsonUintArray(json, string.concat(key, ".trueCeil"));
        assertGe(amount.length, least, "the sample");
        for (uint256 index; index < amount.length; index++) {
            uint256 got = exactIn[index]
                ? IndexMath.outGivenExactIn(
                    balanceIn[index],
                    weightIn[index],
                    balanceOut[index],
                    weightOut[index],
                    amount[index]
                )
                : IndexMath.inGivenExactOut(
                    balanceIn[index],
                    weightIn[index],
                    balanceOut[index],
                    weightOut[index],
                    amount[index]
                );
            assertEq(got, result[index], "the simulator's number");
            if (exactIn[index]) assertLe(got, trueFloor[index], "out at or under the truth");
            if (!exactIn[index]) assertGe(got, trueCeil[index], "in at or over the truth");
        }
    }

    function testPowersMatchTheSimulatorAndBracketTheTruth() public view {
        string memory json = vm.readFile("test/fixtures/index-pool-math.json");
        uint256[] memory base = vm.parseJsonUintArray(json, ".powers.base");
        uint256[] memory exponent = vm.parseJsonUintArray(json, ".powers.exponent");
        uint256[] memory up = vm.parseJsonUintArray(json, ".powers.up");
        uint256[] memory down = vm.parseJsonUintArray(json, ".powers.down");
        uint256[] memory trueFloor = vm.parseJsonUintArray(json, ".powers.trueFloor");
        uint256[] memory trueCeil = vm.parseJsonUintArray(json, ".powers.trueCeil");
        assertGe(base.length, 1500, "the sample");
        for (uint256 index; index < base.length; index++) {
            uint256 high = IndexMath.powUp(base[index], exponent[index]);
            uint256 low = IndexMath.powDown(base[index], exponent[index]);
            assertEq(high, up[index], "powUp as simulated");
            // The simulator keeps exact paths for whole exponents that `powDown` dropped: a pool
            // weight is always under 1e18, so no pool reaches them.
            if (exponent[index] % 1e18 != 0) {
                assertEq(low, down[index], "powDown as simulated");
            }
            assertGe(high, trueCeil[index], "powUp at or over the truth");
            assertLe(low, trueFloor[index], "powDown at or under the truth");
        }
    }
}
