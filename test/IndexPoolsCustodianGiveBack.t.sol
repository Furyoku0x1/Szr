// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsCustodianWorld } from "./IndexPoolsCustodianKit.t.sol";

/// @notice `giveBack` (spec `index-custodians-v3.md` A5, E4, E5): a custodian's earned fees
/// go, no cut and no token moved, into the pool's timed release for all its holders.
contract IndexPoolsCustodianGiveBackTest is IndexPoolsCustodianWorld {
    uint256 internal idB;
    address internal sB;
    address[] internal bToks;

    function setUp() public override {
        super.setUp();
        address[] memory list;
        (idB, list) = _plainForActor();
        bToks = list;
        sB = _shareOf(idB);
        _seed(idB, address(v4), 3e23);
        _seed(idB, alice, 2e23);
        _swapSingle(idB, bToks[0], bToks[1], 1e21, true);
    }

    function testRevertsWhileCollectorActiveNotWhilePending() public {
        pools.proposeCollector(address(v4), makeAddr("collector"));
        // Pending only: anyone may still give back.
        pools.giveBack(idB, address(v4), bToks);
        vm.warp(block.timestamp + 7 days);
        pools.activateCollector(address(v4));
        vm.expectRevert(IndexPoolsState.CollectorActive.selector);
        pools.giveBack(idB, address(v4), bToks);
        vm.expectRevert(IndexPoolsState.NotCustodian.selector);
        pools.giveBack(idB, alice, bToks);
        uint256 unstarted = _create(bToks, _equal(2), FEE, address(0), 0);
        vm.expectRevert(IndexPoolsState.NotStarted.selector);
        pools.giveBack(unstarted, address(morpho), bToks);
    }

    function testMovesExactlyEarnedAndCreditsNothingThisBlock() public {
        address[] memory holders = _holders();
        uint256 earnedBefore = _earnedOf(idB, address(v4), 0);
        assertGt(earnedBefore, 0);
        uint256[] memory others = _earnedAll(holders);
        uint256 balance = ERC20(bToks[0]).balanceOf(address(pools));
        vm.prank(alice);
        pools.giveBack(idB, address(v4), bToks);
        assertEq(_earnedOf(idB, address(v4), 0), 0);
        assertEq(pools.unreleased(idB, bToks[0]), earnedBefore, "earned down == unreleased up");
        assertEq(ERC20(bToks[0]).balanceOf(address(pools)), balance, "no token moves");
        uint256[] memory othersAfter = _earnedAll(holders);
        for (uint256 h = 1; h < holders.length; h++) {
            assertEq(othersAfter[h], others[h], "nothing credited in the same block");
        }
        // Fully released after the schedule, to every holder by share, the custodian too.
        vm.warp(block.timestamp + 1 days);
        assertEq(pools.unreleased(idB, bToks[0]), 0);
        uint256 supply = pools.totalSupply(idB);
        uint256 total;
        uint256[] memory released = _earnedAll(holders);
        for (uint256 h; h < holders.length; h++) {
            uint256 gain = released[h] - (h == 0 ? 0 : others[h]);
            uint256 bal = ERC20(sB).balanceOf(holders[h]);
            assertApproxEqAbs(gain, earnedBefore * bal / supply, 2, "pro rata");
            total += gain;
        }
        assertLe(total, earnedBefore);
        assertApproxEqAbs(total, earnedBefore, holders.length, "nothing lost but rounding");
    }

    function testRepeatedCallsConverge() public {
        uint256 start = _earnedOf(idB, address(v4), 0);
        uint256 supply = pools.totalSupply(idB);
        uint256 last = start;
        for (uint256 i; i < 12; i++) {
            pools.giveBack(idB, address(v4), bToks);
            vm.warp(block.timestamp + 1 days);
            uint256 now_ = _earnedOf(idB, address(v4), 0);
            // Each round the custodian earns back its own fraction, 30%.
            assertApproxEqAbs(now_, last * 3e23 / supply, 2);
            last = now_;
        }
        assertLt(last, start / 1e6, "converges on the other holders");
    }

    function testViewsAgreeWithCollect() public {
        pools.giveBack(idB, address(v4), bToks);
        vm.warp(block.timestamp + 6 hours);
        uint256[] memory due = pools.earned(idB, alice);
        uint256 left = pools.unreleased(idB, bToks[0]);
        vm.prank(alice);
        uint256[] memory paid = pools.collect(idB, bToks);
        assertEq(paid[0], due[0]);
        assertEq(paid[1], due[1]);
        assertEq(pools.unreleased(idB, bToks[0]), left);
    }

    /// The release cannot exceed `uint128` with the stored balance; the rest stays earned.
    function testRoomCapLeavesTheRestEarned() public {
        uint256 earnedBefore = _earnedOf(idB, address(v4), 0);
        uint256 stored = pools.balances(idB)[0];
        uint256 cap = type(uint128).max;
        IndexToken(bToks[0]).mint(address(this), type(uint192).max);
        // Each donation fills 70% of the room left; repeat until less than the fee is left.
        for (uint256 i; i < 80; i++) {
            uint256 room = cap - stored - pools.unreleased(idB, bToks[0]);
            if (room < earnedBefore / 2) break;
            pools.donate(idB, bToks[0], room);
        }
        uint256 roomLeft = cap - stored - pools.unreleased(idB, bToks[0]);
        assertLt(roomLeft, earnedBefore);
        assertGt(roomLeft, 0);
        pools.giveBack(idB, address(v4), bToks);
        assertEq(pools.unreleased(idB, bToks[0]) + stored, cap, "filled to the cap");
        assertEq(_earnedOf(idB, address(v4), 0), earnedBefore - roomLeft, "rest stays earned");
        // A second call moves nothing more and does not revert.
        pools.giveBack(idB, address(v4), bToks);
        assertEq(_earnedOf(idB, address(v4), 0), earnedBefore - roomLeft);
    }

    function _holders() internal view returns (address[] memory list) {
        list = new address[](5);
        list[0] = address(v4);
        list[1] = alice;
        list[2] = address(this);
        list[3] = DEAD_;
        list[4] = address(morpho);
    }

    address internal constant DEAD_ = 0x000000000000000000000000000000000000dEaD;

    function _earnedAll(address[] memory list) internal view returns (uint256[] memory out) {
        out = new uint256[](list.length);
        for (uint256 h; h < list.length; h++) {
            out[h] = _earnedOf(idB, list[h], 0);
        }
    }
}

/// @notice A give-back of an extra fee token at fee index 15 of a 16-fee-token outer pool,
/// released fully while a basket-token release ends first (the mask-cast trap of E4).
contract IndexPoolsCustodianGiveBackNestedTest is IndexPoolsCustodianWorld {
    uint256 internal idB1;
    uint256 internal idB2;
    uint256 internal idA;
    address[] internal innerOne;
    address[] internal innerTwo;

    function setUp() public override {
        super.setUp();
        address[] memory list = _tokens(_same(18, 14));
        innerOne = new address[](8);
        innerTwo = new address[](8);
        for (uint256 i; i < 8; i++) {
            innerOne[i] = list[i];
            innerTwo[i] = list[6 + i];
        }
        idB1 = _poolWithTokens(innerOne, _equal(8), _flat(8), FEE);
        idB2 = _poolWithTokens(innerTwo, _equal(8), _flat(8), FEE);
        address s1 = _shareOf(idB1);
        address s2 = _shareOf(idB2);
        IndexShare(s1).approve(address(pools), type(uint256).max);
        IndexShare(s2).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(s1, s2);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 4e23;
        amounts[1] = 4e23;
        pools.start(idA, amounts, 1e24, FAR);
        _seed(idA, address(v4), 4e23);
        _seed(idA, alice, 2e23);
    }

    function _flat(uint256 n) internal pure returns (uint256[] memory u) {
        u = new uint256[](n);
        for (uint256 i; i < n; i++) {
            u[i] = 1_000_000;
        }
    }

    function testExtraFeeIndexFifteenReleasesFully() public {
        address[] memory fees = nested.feeTokens(idA);
        assertEq(fees.length, 16);
        address last = fees[15];
        // A fee on the inner pool that lists it passes through to A at fee index 15.
        (uint256 innerId, address other) = _innerOf(last);
        _swapSingle(innerId, last, other, 1e22, true);
        uint256 given = _earnedOf(idA, address(v4), 15);
        assertGt(given, 0);
        // A basket release (fee index 0) that ends 12 hours before the give-back's.
        address basket = fees[0];
        pools.donate(idA, basket, 1e21);
        vm.warp(block.timestamp + 12 hours);
        pools.giveBack(idA, address(v4), _one(last));
        assertEq(_earnedOf(idA, address(v4), 15), 0);
        assertEq(pools.unreleased(idA, last), given, "earned down == unreleased up");
        vm.warp(block.timestamp + 12 hours);
        // Settling alice releases (and ends) the basket release while index 15 still runs.
        uint256[] memory due = pools.earned(idA, alice);
        vm.prank(alice);
        uint256[] memory paid = pools.collect(idA, fees);
        for (uint256 i; i < 16; i++) {
            assertEq(paid[i], due[i], "views equal collect");
        }
        assertEq(pools.unreleased(idA, basket), 0);
        uint256 half = pools.unreleased(idA, last);
        assertApproxEqAbs(half, given / 2, 1, "index 15 half released");
        vm.warp(block.timestamp + 12 hours);
        assertEq(pools.unreleased(idA, last), 0, "index 15 fully released");
        due = pools.earned(idA, alice);
        vm.prank(alice);
        paid = pools.collect(idA, fees);
        assertEq(paid[15], due[15]);
        assertApproxEqAbs(paid[15], given / 2 * 2e23 / 1e24, 2, "alice's fifth of the rest");
        _assertSolventAll(fees);
    }

    function _innerOf(address token) internal view returns (uint256 id, address other) {
        for (uint256 i; i < 8; i++) {
            if (innerTwo[i] == token) return (idB2, innerTwo[0]);
            if (innerOne[i] == token) return (idB1, innerOne[0]);
        }
        revert("not an inner token");
    }

    function _assertSolventAll(address[] memory fees) internal view {
        uint256[] memory ids = new uint256[](3);
        ids[0] = idB1;
        ids[1] = idB2;
        ids[2] = idA;
        address[] memory holders = new address[](4);
        holders[0] = address(this);
        holders[1] = alice;
        holders[2] = address(v4);
        holders[3] = 0x000000000000000000000000000000000000dEaD;
        for (uint256 i; i < fees.length; i++) {
            _assertCovered(fees[i], ids, holders);
        }
    }

    function _giveBackAt(uint256 feeIdx) internal returns (address token, uint256 given) {
        token = nested.feeTokens(idA)[feeIdx];
        (uint256 innerId, address other) = _innerOf(token);
        _swapSingle(innerId, token, other, 1e22, true);
        given = _earnedOf(idA, address(v4), feeIdx);
        assertGt(given, 0);
        pools.giveBack(idA, address(v4), _one(token));
    }

    /// A give-back at fee index 8, the first extra release slot.
    function testGiveBackAtFeeIndexEight() public {
        (address token, uint256 given) = _giveBackAt(8);
        assertEq(pools.unreleased(idA, token), given);
        vm.warp(block.timestamp + 12 hours);
        assertApproxEqAbs(pools.unreleased(idA, token), given / 2, 1);
        vm.warp(block.timestamp + 12 hours);
        assertEq(pools.unreleased(idA, token), 0);
    }

    /// `feesPerShare` for an extra fee token counts what its running release has made due.
    function testFeesPerShareViewCountsExtraRelease() public {
        (address token,) = _giveBackAt(15);
        uint256 atStart = pools.feesPerShare(idA, token);
        vm.warp(block.timestamp + 12 hours);
        uint256 viewNow = pools.feesPerShare(idA, token);
        assertGt(viewNow, atStart);
        vm.prank(alice);
        pools.collect(idA, _one(token));
        assertEq(pools.feesPerShare(idA, token), viewNow);
    }

    /// An exit while an extra fee index has a running release pays that release first, so
    /// the caller keeps what was due at its old balance.
    function testExitSettlesExtraReleaseFirst() public {
        _giveBackAt(15);
        vm.warp(block.timestamp + 12 hours);
        uint256 due = pools.earned(idA, alice)[15];
        assertGt(due, 0);
        vm.prank(alice);
        pools.exit(idA, 1e23, _zeros(2), new address[](0), FAR);
        assertEq(pools.earned(idA, alice)[15], due);
    }
}
