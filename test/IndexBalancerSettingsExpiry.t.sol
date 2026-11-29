// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { IndexSettings } from "../src/index/IndexSettings.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev `docs/specs/index-audit-ready.md`, section 1: a ready settings change may be applied
/// for `APPLY_WINDOW` and no longer; an expired one stays visible until it is announced
/// again, which restarts the full delay.
contract IndexBalancerSettingsExpiryTest is BalancerWorld {
    uint256 internal constant KIND_UNIT = 0;
    uint256 internal constant KIND_LIMITS = 1;
    uint256 internal constant KIND_ROUTES = 2;

    address internal token;
    address internal unit;
    IndexPool internal pool;
    uint256 internal window;
    uint256 internal delay;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        window = IndexSettings(address(balancer)).APPLY_WINDOW();
        delay = balancer.CHANGE_DELAY();
        assertEq(window, 7 days, "a week");
    }

    /// A started pool; for the limits and the routes its unit set before the start.
    function _started(uint256 kind) internal {
        address[] memory list = new address[](2);
        (list[0], list[1]) = (token, unit);
        pool = _create(list, _equal(2), FEE, address(balancer), HOOK_GAS);
        address coin = address(new IndexToken(18));
        _readyToken(coin);
        if (kind != KIND_UNIT) settings.setUnit(address(pool), coin);
        if (kind == KIND_ROUTES) unit = coin;
        IndexToken(list[0]).approve(address(pool), type(uint256).max);
        IndexToken(list[1]).approve(address(pool), type(uint256).max);
        pool.start(_amounts(1000e18, 1000e18), 1e24, FAR);
    }

    /// Announces a change of `kind`, its value told apart by `which`.
    function _announce(uint256 kind, uint256 which) internal {
        if (kind == KIND_UNIT) {
            settings.setUnit(address(pool), address(uint160(0xC0FFEE + which)));
        }
        if (kind == KIND_LIMITS) settings.setLimits(address(pool), 1e15 + which, which);
        if (kind == KIND_ROUTES) {
            uint24 fee = which == 0 ? 3000 : 500;
            settings.setRoutes(
                address(pool), token, _routes(_venue(token, unit, 1.05e18, DEEP, fee))
            );
        }
    }

    function _apply(uint256 kind) internal {
        if (kind == KIND_UNIT) settings.applyChange(address(pool), address(pool));
        if (kind == KIND_LIMITS) settings.applyChange(address(pool), address(0));
        if (kind == KIND_ROUTES) settings.applyChange(address(pool), token);
    }

    /// Each kind: not before `ready`, at `ready`, at `ready + APPLY_WINDOW`, and not one
    /// second after.
    function testEachKindAppliesWithinTheWindowOnly() public {
        for (uint256 kind; kind < 3; kind++) {
            uint256 snapshot = vm.snapshotState();
            _started(kind);
            _announce(kind, 0);
            uint256 ready = block.timestamp + delay;
            uint256 base = vm.snapshotState();
            vm.warp(ready - 1);
            vm.expectRevert(IndexBalancerState.NotReady.selector);
            _apply(kind);
            vm.warp(ready);
            _apply(kind);
            vm.revertToState(base);
            vm.warp(ready + window);
            _apply(kind);
            vm.revertToState(base);
            vm.warp(ready + window + 1);
            vm.expectRevert(IndexSettings.Expired.selector);
            _apply(kind);
            vm.revertToState(snapshot);
        }
    }

    /// An expired change stays in view, cannot be applied by anyone, and once announced
    /// again waits the full delay before it applies.
    function testAnExpiredChangeIsAnnouncedAgainWithTheFullDelay() public {
        for (uint256 kind; kind < 3; kind++) {
            uint256 snapshot = vm.snapshotState();
            _started(kind);
            _announce(kind, 0);
            vm.warp(block.timestamp + delay + window + 1);
            _assertPending(kind, true);
            vm.prank(makeAddr("anyone"));
            vm.expectRevert(IndexSettings.Expired.selector);
            _apply(kind);
            _announce(kind, 1);
            uint256 ready = block.timestamp + delay;
            vm.warp(ready - 1);
            vm.expectRevert(IndexBalancerState.NotReady.selector);
            _apply(kind);
            vm.warp(ready);
            _apply(kind);
            _assertPending(kind, false);
            vm.revertToState(snapshot);
        }
    }

    function _assertPending(uint256 kind, bool expected) internal view {
        uint256 ready;
        if (kind == KIND_UNIT) (, ready) = settings.pendingUnit(address(pool));
        if (kind == KIND_LIMITS) ready = settings.limitsReadyAt(address(pool));
        if (kind == KIND_ROUTES) (, ready) = settings.pendingRoutes(address(pool), token);
        assertEq(ready != 0, expected, "pending");
    }
}
