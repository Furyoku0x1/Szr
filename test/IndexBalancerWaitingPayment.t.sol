// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancer } from "../src/index/IndexBalancer.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld, IndexRouter } from "./utils/IndexBalancerWorld.sol";

/// @dev A payment waiting in an unlocked pool manager that the pool manager will not settle,
/// more than `type(int128).max` raw units (`docs/specs/index-balancer-fixes.md`, 3): before a
/// swap it blocks, as a waiting payment that cannot be sent back does; after a swap and in a
/// keeper's call nothing reverts.
contract IndexBalancerWaitingPaymentTest is BalancerWorld {
    /// More than the pool manager can count in one settle.
    uint256 internal constant HUGE = uint256(uint128(type(int128).max)) + 1;

    address internal token;
    address internal unit;
    IndexPool internal pool;
    IndexRouter internal router;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
        router = new IndexRouter(manager);
        IndexToken(unit).transfer(address(router), HUGE + 100e18);
        router.approve(unit, address(pool));
    }

    /// With a gap before the swap, the search before it reaches the payment, cannot settle
    /// it, and the swap is refused.
    function testAnUnsettlablePaymentBlocksBeforeASwap() public {
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        vm.expectCall(
            address(manager), abi.encodeCall(IPoolManager.settleFor, (address(router)))
        );
        uint256 mode = router.PAY_ONLY();
        bytes memory buy = _buy(10e18);
        // The pool turns the hook's `Blocked` into its own refusal.
        vm.expectRevert(IndexPool.HookBlocked.selector);
        router.run(mode, unit, HUGE, buy);
    }

    /// In line before the swap, a gap after it: the search after it reaches the payment,
    /// cannot settle it, and the swap stands.
    function testAnUnsettlablePaymentAfterASwapDoesNotRevert() public {
        _attach(pool, unit, token, _venue(token, unit, 1e18, DEEP, 3000), 1e15, 0);
        vm.expectCall(
            address(manager), abi.encodeCall(IPoolManager.settleFor, (address(router)))
        );
        vm.recordLogs();
        router.run(router.PAY_ONLY(), unit, HUGE, _buy(100e18));
        assertEq(_balanced(), 0, "nothing balanced");
        assertLt(IndexToken(token).balanceOf(address(pool)), 1000e18, "the swap went through");
    }

    /// A keeper's call has nobody to credit and returns.
    function testAnUnsettlablePaymentInAKeepersCallDoesNotRevert() public {
        _attach(pool, unit, token, _venue(token, unit, 1.05e18, DEEP, 3000), 1e15, 0);
        bytes memory call = abi.encode(
            address(balancer),
            abi.encodeCall(IndexBalancer.balance, (address(pool), token, unit))
        );
        vm.recordLogs();
        router.run(router.PAY_ONLY(), unit, HUGE, call);
        assertEq(_balanced(), 0, "nothing balanced");
    }

    /// The router's buy of the token with `amount` of the unit.
    function _buy(uint256 amount) internal view returns (bytes memory) {
        return abi.encode(
            address(pool),
            abi.encodeCall(
                IndexPool.swap, (unit, token, amount, true, 0, address(router), block.timestamp)
            )
        );
    }

    function _balanced() internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != address(balancer)) continue;
            if (logs[index].topics[0] == IndexBalancer.Balanced.selector) count++;
        }
    }
}
