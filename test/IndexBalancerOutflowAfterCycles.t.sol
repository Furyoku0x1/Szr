// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { console } from "forge-std/console.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev A known behaviour, documented (`docs/specs/index-balancer-fixes.md`, tests only):
/// after a call after a swap that ran three cycles on a gap of three caps, the cheap token
/// is at the pool's outflow floor for the window, so a second user's buy of it in the same
/// window is refused by the pool's outflow limit.
contract IndexBalancerOutflowAfterCyclesTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        _attach(pool, unit, token, _venue(token, unit, 3e18, DEEP, 3000), 1e15, 0);
    }

    function testASecondBuyAfterThreeCyclesMeetsTheOutflowLimit() public {
        vm.recordLogs();
        vm.prank(address(pool));
        balancer.afterSwap{ gas: 5_200_000 }(address(this), unit, token, 0, 0);
        assertEq(_cycles(), 3, "three cycles after the swap");
        uint256[3] memory shares = [uint256(1), 5, 10];
        for (uint256 index; index < shares.length; index++) {
            uint256 amount = 1000e18 * shares[index] / 100;
            bytes4 refusal;
            try pool.swap(unit, token, amount, true, 0, address(this), FAR) {
                refusal = bytes4(0);
            } catch (bytes memory reason) {
                refusal = bytes4(reason);
            }
            console.log("buy % of the balance, refused by OutflowLimit", shares[index]);
            console.log("  ", refusal == IndexPool.OutflowLimit.selector);
            assertEq(refusal, IndexPool.OutflowLimit.selector, "refused at the outflow limit");
        }
    }

    function _cycles() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.Balanced.selector) count++;
        }
    }
}
