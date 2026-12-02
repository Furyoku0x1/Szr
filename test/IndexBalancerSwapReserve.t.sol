// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, MockIndexHook } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev What a caller sees of the frozen pool's swap reserve (`docs/specs/index-balancer-
/// amsterdam.md`, E4), as a test only. The pool refuses a hooked swap unless it has
/// `2 * callGas + SWAP_GAS` (1,400,000; it was 450,000) to spare, so that a caller cannot
/// send enough to run the swap but too little for a hook call. Under Amsterdam's rules a
/// first-ever swap costs about 972,000 on mock tokens and 1,008,739 on the live ones, which
/// the old 450,000 did not cover. This measures what a caller sees, with the balancer as
/// hook and with a hook that burns its whole allowance.
contract IndexBalancerSwapReserveTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hookedAt(1_000_000, list, _equal(2), _amounts(1000e18, 1000e18));
        IndexToken(unit).approve(address(pool), type(uint256).max);
    }

    /// 0 through, 1 `InsufficientGas`, 2 out of gas (no data), 3 anything else.
    function _try(uint256 gas) internal returns (uint256 kind) {
        uint256 snapshot = vm.snapshotState();
        try pool.swap{ gas: gas }(unit, token, 1e18, true, 0, address(this), FAR) {
            kind = 0;
        } catch (bytes memory reason) {
            if (reason.length == 0) kind = 2;
            else if (bytes4(reason) == IndexPool.InsufficientGas.selector) kind = 1;
            else kind = 3;
        }
        vm.revertToState(snapshot);
    }

    /// What a caller sees for the pool: the gas the pool requires on entry, the last level it
    /// refuses with `InsufficientGas`, and the least that passes. A swap sent with exactly
    /// what the check asks for (plus the few thousand the call itself costs) passes under
    /// both rule sets, which `SWAP_GAS` of 1,400,000 guarantees: the live locked step is at
    /// most 1,008,739 under Amsterdam's rules.
    function _search(string memory name) internal {
        uint256 callGas = pool.hookGas() * 64 / 63 + pool.HOOK_CALL_GAS();
        uint256 required = 2 * callGas + pool.SWAP_GAS();
        uint256 refusedBelow;
        uint256 passesFrom;
        for (uint256 gas = required - 50_000; gas <= required + 4_000_000; gas += 1000) {
            uint256 kind = _try(gas);
            assertLt(kind, 2, "neither out of gas nor another failure");
            if (kind == 1) refusedBelow = gas;
            if (kind == 0) {
                passesFrom = gas;
                break;
            }
        }
        console2.log(name);
        console2.log("  required on entry", required);
        console2.log("  last gas refused InsufficientGas", refusedBelow);
        console2.log("  least gas that passes", passesFrom);
        assertGt(passesFrom, 0, "the swap passes with enough gas");
        assertLe(passesFrom, required + 12_000, "it passes at what the check asks for");
    }

    /// The balancer as hook: it gives back what it does not use, so a swap sent with just
    /// the pool's requirement has the swap's gas and more.
    function testWithTheBalancerAsHook() public {
        _search("balancer hook");
    }

    /// A hook that burns all of its allowance each time: the swap, run between two hook
    /// calls each given `hookGas`, has what is left, and the after-swap check of the pool
    /// (`gasleft() < callGas`) still passes at the entry level.
    function testWithAHookThatBurnsItsAllowance() public {
        address[] memory list = new address[](2);
        (list[0], list[1]) = (token, unit);
        MockIndexHook mock = new MockIndexHook();
        pool = _create(list, _equal(2), FEE, address(mock), 1_000_000);
        IndexToken(token).approve(address(pool), type(uint256).max);
        IndexToken(unit).approve(address(pool), type(uint256).max);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
        mock.setPool(pool);
        mock.setMode(MockIndexHook.Mode.Burn);
        _search("hook that burns its allowance");
    }
}
