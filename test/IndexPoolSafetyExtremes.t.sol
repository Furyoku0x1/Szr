// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld } from "./utils/IndexWorld.sol";

/// A real pool with two reads added: the outflow check on a given level, and a token's
/// release, so the limit and the release can be held to the exact unit.
contract IndexPoolProbe is IndexPool {
    constructor(address[] memory list, uint256[] memory weights_)
        IndexPool(
            "Probe",
            "PRB",
            list,
            weights_,
            1e13,
            address(0xFEE),
            address(0),
            0,
            false,
            msg.sender
        )
    { }

    function mintShares(uint256 shares) external {
        _mint(address(0xBEEF), shares);
    }

    function checkOutflow(uint256 newBalance, Level memory level) external view {
        _checkOutflow(newBalance, level);
    }

    function release(uint256 index) external view returns (Release memory) {
        return releases[index];
    }
}

/// @dev `docs/specs/index-pool-math-tests.md`, sections C and E at the extremes: the outflow
/// limit at `type(uint128).max` balances of a 0- and an 18-decimal token and a supply of
/// `type(uint128).max`, to the exact unit; and `_timeLeft` and `_due` with 1-wei donations on
/// a held amount of `uint128` scale and the reverse, at the first and the last second of a
/// release.
contract IndexPoolSafetyExtremesTest is IndexWorld {
    uint256 internal constant MAX = type(uint128).max;
    uint256 internal probes;

    function _probe(uint256[] memory amounts, uint256 shares)
        internal
        returns (IndexPoolProbe probe, address[] memory list)
    {
        // Fixed ascending addresses keep the 0-decimal token first in every probe.
        list = new address[](2);
        for (uint256 index; index < 2; index++) {
            list[index] = address(uint160(0x20000 + probes * 16 + index));
            deployCodeTo(
                "IndexWorld.sol:IndexToken", abi.encode(uint8(index * 18)), list[index]
            );
        }
        probes++;
        probe = new IndexPoolProbe(list, _equal(2));
        for (uint256 index; index < 2; index++) {
            IndexToken(list[index]).mint(address(this), MAX);
            IndexToken(list[index]).approve(address(probe), type(uint256).max);
        }
        probe.start(amounts, shares, FAR);
    }

    /// The token at `out` starts at `type(uint128).max`, the other at half, the supply at
    /// `type(uint128).max`. Drained by exact-out swaps to exactly `ceil(70% × max)` it
    /// passes; one smallest trade further is refused.
    function _drainToTheFloor(uint256 out) internal {
        uint256[] memory amounts = new uint256[](2);
        amounts[out] = MAX;
        amounts[1 - out] = MAX / 2;
        (IndexPoolProbe probe, address[] memory list) = _probe(amounts, MAX);
        uint256 floor = FixedPointMathLib.divUp(MAX * 70, 100);
        while (probe.balances()[out] > floor) {
            uint256 piece = probe.balances()[out] - floor;
            uint256 tenth = probe.balances()[out] / 10;
            if (piece > tenth) piece = tenth;
            probe.swap(list[1 - out], list[out], piece, false, FAR, address(this), FAR);
        }
        assertEq(probe.balances()[out], floor, "exactly at the floor");
        assertEq(probe.totalSupply(), MAX, "the supply");
        uint256 smallest = out == 0 ? 1 : 1e6;
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        probe.swap(list[1 - out], list[out], smallest, false, FAR, address(this), FAR);
    }

    function testOutflowAtTheLargestZeroDecimalBalance() public {
        _drainToTheFloor(0);
    }

    function testOutflowAtTheLargestEighteenDecimalBalance() public {
        _drainToTheFloor(1);
    }

    /// The check itself at the largest figures, to the unit: the least balance that passes
    /// is `ceil(70% × balance × supply / levelSupply)`, and one less fails, for supplies up to
    /// 2^255, against the current level and against the previous one.
    function testOutflowBoundaryIsExactAtTheLargestFigures() public {
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e30;
        amounts[1] = 1e30;
        (IndexPoolProbe probe,) = _probe(amounts, MAX);
        uint256[4] memory levelSupplies = [MAX, MAX - 1, MAX * 3, uint256(1) << 255];
        uint256[4] memory extra = [uint256(0), 0, 0, (uint256(1) << 255) - MAX];
        uint256 minted;
        for (uint256 at; at < 4; at++) {
            probe.mintShares(extra[at] - minted);
            minted = extra[at];
            _boundary(probe, MAX, levelSupplies[at]);
            _boundary(probe, MAX - 7, levelSupplies[at]);
        }
    }

    function _boundary(IndexPoolProbe probe, uint256 balance, uint256 levelSupply) internal {
        uint256 supply = probe.totalSupply();
        // Two ceilings of whole divisions in turn are the ceiling of the one division.
        uint256 least = FixedPointMathLib.divUp(
            FixedPointMathLib.fullMulDivUp(balance * 70, supply, levelSupply), 100
        );
        assertLe(least, MAX, "a balance the pool can hold");
        IndexPool.Level memory current = IndexPool.Level(1, balance, levelSupply, 0, 0);
        probe.checkOutflow(least, current);
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        probe.checkOutflow(least - 1, current);
        // The same floor as the previous window's level, behind a current one that fails.
        IndexPool.Level memory previous = IndexPool.Level(1, MAX, 1, balance, levelSupply);
        probe.checkOutflow(least, previous);
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        probe.checkOutflow(least - 1, previous);
    }

    /// A pool of the 18-decimal token able to take a donation of nearly `type(uint128).max`.
    function _donationProbe() internal returns (IndexPoolProbe probe, address token) {
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1000;
        amounts[1] = 1e21;
        address[] memory list;
        (probe, list) = _probe(amounts, 1e24);
        token = list[1];
        IndexToken(token).mint(address(this), MAX);
    }

    /// What was given less the cut, what has been released and what is held: released
    /// never exceeds the given, the two always add up to it, and the release ends no later
    /// than `DONATION_RELEASE` after the last donation.
    function _checkRelease(IndexPoolProbe probe, address token, uint256 given, uint256 last)
        internal
        view
    {
        uint256 released = probe.balances()[1] - 1e21;
        assertLe(released, given, "released at most what was given");
        assertEq(released + probe.unreleased(token), given, "released plus held");
        uint256 end = probe.release(1).end;
        if (probe.unreleased(token) > 0) {
            assertLe(end, last + probe.DONATION_RELEASE(), "ends within a period");
        }
    }

    function _give(IndexPoolProbe probe, address token, uint256 amount)
        internal
        returns (uint256 net)
    {
        probe.donate(token, amount);
        net = amount - amount * probe.DONATION_CUT_BPS() / 10_000;
    }

    /// A held amount of `uint128` scale, then 1-wei donations at its first second, its last
    /// second, and one a second through its last hour: none moves its end later, and every
    /// unit of it arrives by the end.
    function testDustOnALargeHeldAmount() public {
        (IndexPoolProbe probe, address token) = _donationProbe();
        uint256 large = MAX - 1e21 - 1e6;
        uint256 given = _give(probe, token, large);
        uint256 end = probe.release(1).end;
        given += _give(probe, token, 1);
        assertEq(probe.release(1).end, end, "1 wei at the first second moves nothing");
        _checkRelease(probe, token, given, block.timestamp);
        vm.warp(end - 3600);
        for (uint256 second; second < 3599; second++) {
            given += _give(probe, token, 1);
            assertLe(probe.release(1).end, end, "dust never holds it back");
            _checkRelease(probe, token, given, block.timestamp);
            vm.warp(block.timestamp + 1);
        }
        assertEq(block.timestamp, end - 1, "the last second");
        given += _give(probe, token, 1);
        _checkRelease(probe, token, given, block.timestamp);
        vm.warp(probe.release(1).end);
        _checkRelease(probe, token, given, block.timestamp);
        assertEq(probe.unreleased(token), 0, "all released by the end");
    }

    /// One wei held, then a donation of `uint128` scale at its first second and, in a second
    /// pool, at its last: the large one sets a full period, and the wei is never lost.
    function testALargeDonationOnDust() public {
        for (uint256 late; late < 2; late++) {
            (IndexPoolProbe probe, address token) = _donationProbe();
            uint256 given = _give(probe, token, 1);
            uint256 start = block.timestamp;
            if (late == 1) vm.warp(start + probe.DONATION_RELEASE() - 1);
            given += _give(probe, token, MAX - 1e21 - 1e6);
            uint256 at = block.timestamp;
            uint256 end = probe.release(1).end;
            // Late, the wei's one second left pulls the average a second short of a period.
            assertEq(end, at + probe.DONATION_RELEASE() - late, "a full period, rounded down");
            _checkRelease(probe, token, given, at);
            vm.warp(end - 1);
            _checkRelease(probe, token, given, at);
            vm.warp(end);
            _checkRelease(probe, token, given, at);
            assertEq(probe.unreleased(token), 0, "all released by the end");
        }
    }
}
