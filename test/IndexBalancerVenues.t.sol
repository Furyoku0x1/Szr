// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexBalancerState } from "../src/index/IndexBalancerState.sol";
import { BalancerWorld } from "./utils/IndexBalancerWorld.sol";

/// @dev A v4 venue with no liquidity in range has no price (`docs/specs/index-hardening.md`,
/// C1): beside a good venue, it neither hides the good one nor gets the pair set aside.
contract IndexBalancerVenuesTest is BalancerWorld {
    address internal token;
    address internal unit;
    IndexPool internal pool;

    function setUp() public override {
        super.setUp();
        address[] memory list = _two(18, 18);
        (token, unit) = (list[0], list[1]);
        pool = _hooked(list, _equal(2), _amounts(1000e18, 1000e18));
    }

    /// A good venue at 1.05 units and an empty one at `price`; the pool says 1.
    function _withEmpty(uint256 price) internal {
        PoolKey memory good = _venue(token, unit, 1.05e18, DEEP, 3000);
        PoolKey memory empty = _venue(token, unit, price, 0, 500);
        IndexBalancerState.Route[] memory routes = new IndexBalancerState.Route[](2);
        routes[0] = IndexBalancerState.Route(false, good, address(0));
        routes[1] = IndexBalancerState.Route(false, empty, address(0));
        _attachRoutes(pool, unit, token, routes, 1e15, 0);
    }

    /// One hooked swap balances the pair against the good venue, and nothing is set aside.
    function _assertBalancedOnGood() internal {
        vm.recordLogs();
        _swap(pool, unit, token, 1e18, true);
        assertGe(_assertInvariants(pool), 1, "balanced");
        uint256 price = _poolPrice(pool, token, unit);
        assertLt(_distance(price, 1.05e18), 0.01e18, "closed against the good venue");
        (uint64 until,) = settings.benched(keccak256(abi.encode(address(pool), unit, token)));
        assertEq(until, 0, "nothing set aside");
        (until,) = settings.benched(keccak256(abi.encode(address(pool), token, unit)));
        assertEq(until, 0, "nothing set aside");
    }

    /// Empty and priced past `MAX_EDGE`'s 25x: without C1 the pair would read as broken,
    /// which is no gap, and the good venue's gap would be hidden.
    function testEmptyVenuePricedBeyondTheEdgeLimit() public {
        _withEmpty(100e18);
        _assertBalancedOnGood();
    }

    /// Empty and priced attractively: without C1 its plan would be tried, fail, and set the
    /// pair aside.
    function testEmptyVenuePricedAttractively() public {
        _withEmpty(1.08e18);
        _assertBalancedOnGood();
    }
}
