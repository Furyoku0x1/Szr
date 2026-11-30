// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// @dev `docs/specs/index-pool-math-tests.md`, section F: a token that calls back into the
/// pool from its transfer, during each of the eight calls that move a token, tries each
/// external function and each view in turn, every pair without exception. Every function that
/// changes state, and every view that reads the book or the supply (`balances`, `quoteSwap`,
/// `growthIndex`, `previewJoin`, `previewExit`, `totalSupply`), reverts `Reentrancy`. The
/// views left open (`unreleased`, `owed`, `deferred`) read one figure each, and each must show
/// exactly the figure before the outer call or exactly the one after it, as `_seesAfter` says,
/// never a third, half-made value.
contract IndexPoolSafetyCallbackTest is IndexWorld {
    // The outer calls, each with the token whose transfer calls back.
    uint256 internal constant SWAP_IN = 0; // the token in, as it is pulled
    uint256 internal constant SWAP_OUT = 1; // the token out, as it is sent
    uint256 internal constant JOIN = 2; // the second token pulled, the first already booked
    uint256 internal constant EXIT = 3; // the second token sent
    uint256 internal constant DONATE = 4;
    uint256 internal constant CLAIM = 5;
    uint256 internal constant PAY = 6;
    uint256 internal constant CLAIM_TO = 7; // the deferred token, sent to another address
    uint256 internal constant OUTERS = 8;

    // The inner calls. The last three are the views that are not guarded.
    uint256 internal constant INNERS = 18;
    uint256 internal constant FIRST_OPEN = 15;

    IndexPool internal pool;
    address internal first;
    address internal second;

    function setUp() public override {
        super.setUp();
        pool = _pool(_pair(18, 6), _weights(6e17, 4e17), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        first = list[0];
        second = list[1];
        // A fee owed in the first token, a donation of it half released, and an amount of it
        // deferred for this contract, so claim, payProtocol and unreleased all have a figure.
        _swap(pool, first, second, 10 ** IndexToken(first).decimals(), true);
        pool.donate(first, 1000 * 10 ** IndexToken(first).decimals());
        address[] memory deferring = new address[](1);
        deferring[0] = first;
        pool.exit(1e20, _zeros(2), deferring, FAR);
        vm.warp(block.timestamp + 1 days);
    }

    function testEveryCallFromEveryTransferCallbackIsRefusedOrSettled() public {
        uint256 checked;
        for (uint256 outer; outer < OUTERS; outer++) {
            for (uint256 inner; inner < INNERS; inner++) {
                uint256 state = vm.snapshotState();
                _try(outer, inner);
                vm.revertToState(state);
                checked++;
            }
        }
        assertEq(checked, OUTERS * INNERS, "every pair");
    }

    function _try(uint256 outer, uint256 inner) internal {
        address token = _callbackToken(outer);
        uint256 before = _openFigure(inner);
        IndexToken(token).setReenter(address(pool), _innerCall(inner));
        _outer(outer);
        assertTrue(IndexToken(token).reentered(), "the callback ran");
        bool ok = IndexToken(token).reenterOk();
        bytes memory result = IndexToken(token).reenterResult();
        if (inner < FIRST_OPEN) {
            assertFalse(ok, "refused");
            assertEq(bytes4(result), ReentrancyGuard.Reentrancy.selector, "by the lock");
            assertEq(result.length, 4, "only the lock's error");
        } else {
            assertTrue(ok, "an open view returns");
            uint256 seen = abi.decode(result, (uint256));
            uint256 expected = _seesAfter(outer, inner) ? _openFigure(inner) : before;
            assertEq(seen, expected, "the settled figure");
        }
        address[] memory holders = new address[](1);
        holders[0] = address(this);
        _assertSolvent(pool, holders);
    }

    function _callbackToken(uint256 outer) internal view returns (address) {
        if (outer == SWAP_OUT) return second;
        if (outer == JOIN) return second;
        if (outer == EXIT) return second;
        return first;
    }

    function _outer(uint256 outer) internal {
        uint256 unit = 10 ** IndexToken(first).decimals();
        if (outer == SWAP_IN) _swap(pool, first, second, unit, true);
        if (outer == SWAP_OUT) {
            _swap(pool, first, second, 10 ** IndexToken(second).decimals(), false);
        }
        if (outer == JOIN) pool.join(1e21, _maxes(2), FAR);
        if (outer == EXIT) pool.exit(1e21, _zeros(2), _none(), FAR);
        if (outer == DONATE) pool.donate(first, unit);
        if (outer == CLAIM) assertGt(pool.claim(first), 0, "a claim paid");
        if (outer == PAY) assertGt(pool.payProtocol(first), 0, "the protocol paid");
        if (outer == CLAIM_TO) assertGt(pool.claim(first, address(0xCAFE)), 0, "a claim sent");
    }

    function _innerCall(uint256 inner) internal view returns (bytes memory) {
        if (inner == 0) {
            return abi.encodeCall(pool.swap, (first, second, 1e18, true, 0, address(this), FAR));
        }
        if (inner == 1) return abi.encodeCall(pool.join, (1e18, _maxes(2), FAR));
        if (inner == 2) return abi.encodeCall(pool.exit, (1, _zeros(2), _none(), FAR));
        if (inner == 3) return abi.encodeWithSignature("claim(address)", first);
        if (inner == 4) return abi.encodeCall(pool.donate, (first, 1));
        if (inner == 5) return abi.encodeCall(pool.payProtocol, (first));
        if (inner == 6) return abi.encodeCall(pool.start, (_maxes(2), 1e12, FAR));
        if (inner == 7) return abi.encodeCall(pool.balances, ());
        if (inner == 8) return abi.encodeCall(pool.quoteSwap, (first, second, 1e18, true));
        if (inner == 9) return abi.encodeCall(pool.growthIndex, ());
        if (inner == 10) return abi.encodeCall(pool.previewJoin, (1e18));
        if (inner == 11) return abi.encodeCall(pool.previewExit, (1e18));
        if (inner == 12) return abi.encodeCall(pool.quoteSwap, (first, second, 1e6, false));
        if (inner == 13) {
            return abi.encodeWithSignature("claim(address,address)", first, address(0xCAFE));
        }
        if (inner == 14) return abi.encodeCall(pool.totalSupply, ());
        if (inner == 15) return abi.encodeCall(pool.unreleased, (first));
        if (inner == 16) return abi.encodeCall(pool.owed, (first));
        return abi.encodeCall(pool.deferred, (address(this), first));
    }

    /// Which figure an open view shows from inside each outer call: the one after it where
    /// the call wrote that figure before the transfer, the one before it otherwise.
    function _seesAfter(uint256 outer, uint256 inner) internal pure returns (bool) {
        if (inner == 16) {
            if (outer == SWAP_OUT) return true;
            return outer == PAY;
        }
        if (inner == 17) {
            if (outer == CLAIM) return true;
            return outer == CLAIM_TO;
        }
        return false;
    }

    function _openFigure(uint256 inner) internal view returns (uint256) {
        if (inner == 15) return pool.unreleased(first);
        if (inner == 16) return pool.owed(first);
        if (inner == 17) return pool.deferred(address(this), first);
        return 0;
    }
}
