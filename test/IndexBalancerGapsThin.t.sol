// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { PoolKey } from "v4-core/types/PoolKey.sol";
import { IndexBalancerThinVenueTest } from "./IndexBalancerThinVenue.t.sol";

/// @dev Named gap of `docs/specs/index-test-gaps.md`: in the ladder cases, THIN 3 and 4, a
/// second real gap opened within `BENCH_TIME` is captured as in the world without the
/// attack, and nothing is set aside, as `_again` holds cases 1, 2, 5 and 7 to.
contract IndexBalancerGapsThinTest is IndexBalancerThinVenueTest {
    function testCase3SecondGapIsCaptured() public {
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thin = _bare(a, 1.1e18, 500);
        _ladder(thin, PAYING_RUNGS, PAYING_DUST, true);
        assertEq(_initialised(thin, PAYING_RUNGS + 1, true), PAYING_RUNGS + 1, "the rungs");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _measure();
        _again(3, again);
    }

    function testCase4SecondGapIsCaptured() public {
        Outcome memory again = _baselineAgain();
        _honest();
        PoolKey memory thin = _bare(a, 2e18, 500);
        _ladder(thin, GAS_RUNGS, WEI_DUST, true);
        assertEq(_initialised(thin, GAS_RUNGS + 1, true), GAS_RUNGS + 1, "the rungs");
        _listTwo(a, thin, honestA);
        _listOne(b, honestB);
        _measure();
        _again(4, again);
    }
}
