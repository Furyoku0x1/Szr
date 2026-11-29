// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Vm } from "forge-std/Vm.sol";
import { MultiWorld } from "./ArbitrageMultiToken.t.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev Kills mutant Y19 (docs/specs/hook-mutation-kills.md) on the real hook: a two-link cycle
/// in USD's book (usdCoin, first, wethDai, usdDai) whose far link, wethDai, is a venue of DAI's
/// book. DAI's book must see wethDai's new price in the same search, before the swap.
contract ArbitrageMultiRequoteTest is MultiWorld {
    PoolKey internal both;

    function _world() internal {
        hook.setProfitToken(address(dai), desk);
        address[] memory tokens = new address[](3);
        tokens[0] = address(backing);
        tokens[1] = address(usd);
        tokens[2] = address(dai);
        vm.startPrank(team);
        hook.setLimits(id, address(usd), 0, 1e15, 1.0001e18);
        hook.setMinimumProfit(id, address(dai), 1e15);
        hook.setTokens(id, tokens);
        vm.stopPrank();
        both = _create(address(backing), address(usd), 3_000);
        _lead(address(dai), address(usd), _list(_id(usdDai)));
        _lead(address(dai), address(backing), _list(_id(wethDai)));
        vm.startPrank(team);
        hook.setConnector(id, stable, false);
        hook.setConnector(id, first, true);
        hook.setConnector(id, wethDai, true);
        hook.setConnector(id, both, true);
        hook.setConnector(id, usdCoin, true);
        tokens = new address[](2);
        tokens[0] = address(usd);
        tokens[1] = address(dai);
        hook.setTokens(id, tokens);
        vm.stopPrank();
    }

    /// DAI's book cycles against wethDai before the swap, and no cycle fails on a stale price.
    function testFarLinkIsPricedAgainInTheOtherBook() public {
        _world();
        _trade(usdCoin, address(usd), 20_000e18);
        _limits(address(usd), 1e15);
        vm.recordLogs();
        _trade(usdCoin, address(usd), 1e15);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 swapped = bytes32(uint256(uint160(address(swapper))));
        bool filled;
        uint256 daiBefore;
        uint256 failed;
        for (uint256 index; index < logs.length; index++) {
            bytes32 topic = logs[index].topics[0];
            if (topic == IPoolManager.Swap.selector) {
                if (logs[index].topics[2] == swapped) filled = true;
            }
            if (topic == ArbitrageLogic.CycleFailed.selector) failed++;
            if (topic != ArbitrageLogic.Arbitraged.selector) continue;
            if (filled) continue;
            if (logs[index].topics[1] != _id(usdDai)) continue;
            if (logs[index].topics[2] == _id(wethDai)) daiBefore++;
        }
        assertEq(failed, 0, "no cycle failed");
        assertGe(daiBefore, 1, "DAI's book closed its gap before the swap");
    }
}
