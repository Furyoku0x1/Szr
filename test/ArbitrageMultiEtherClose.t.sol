// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { WrapWorld } from "./ArbitrageWrap.t.sol";
import { ArbitrageProbe } from "./utils/ArbitrageProbe.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev Mutation kills (docs/specs/hook-mutation-kills.md, Y11): a multi-book swap in a pool
/// of ETH and USD, with a venue of WETH and USD, the ether twin.
contract ArbitrageMultiEtherCloseTest is WrapWorld {
    function _market() internal returns (PoolKey memory hooked, PoolKey memory venue) {
        address[] memory tokens = new address[](3);
        tokens[0] = address(0);
        tokens[1] = address(backing);
        tokens[2] = address(usd);
        vm.prank(team);
        hook.setTokens(id, tokens);
        _lead(address(backing), address(coin), new bytes32[](0));
        hooked = _make(address(0), address(usd), 3_000, address(hook));
        venue = _make(address(backing), address(usd), 500, address(0));
        _venue(venue);
        _lead(address(0), address(usd), _list(_id(hooked)));
        _lead(address(backing), address(usd), _list(_id(venue)));
        _limits(address(0), 1e15);
        _limits(address(backing), 1e15);
    }

    /// A cycle against a venue on the twin is no reason to look from that venue next: the twin's
    /// pool is not one of this book's token. The swap closes the gap with one clean cycle and
    /// follows nowhere.
    function testCycleAgainstATwinVenueFollowsNowhere() public {
        (PoolKey memory hooked, PoolKey memory venue) = _market();
        ArbitrageProbe probe = _probeInHook();
        (, address[] memory bases,) = probe.centresOf(id, _id(hooked), hooked);
        assertEq(bases.length, 2, "two books");
        _in(venue, address(usd), 50_000e18);
        vm.recordLogs();
        _in(hooked, address(usd), 1e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 arb;
        uint256 failed;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] == ArbitrageLogic.Arbitraged.selector) arb++;
            if (logs[index].topics[0] == ArbitrageLogic.CycleFailed.selector) failed++;
        }
        assertEq(arb, 1, "one cycle");
        assertEq(failed, 0, "none failed");
    }
}
