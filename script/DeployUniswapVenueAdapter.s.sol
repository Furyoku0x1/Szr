// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Script } from "forge-std/Script.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../src/index/venues/UniswapVenueAdapter.sol";

/// @notice Deploys the V2 index-pool venue adapter.
/// @dev Set `INDEX_POOLS` to the singleton address. The manager must approve the adapter and
/// each V2 factory, then register qualifying pairs through IndexPools.
contract DeployUniswapVenueAdapter is Script {
    error MissingIndexPools();

    function run() external returns (UniswapVenueAdapter adapter) {
        return run(IIndexPoolsVenueAccess(vm.envAddress("INDEX_POOLS")));
    }

    function run(IIndexPoolsVenueAccess indexPools)
        public
        returns (UniswapVenueAdapter adapter)
    {
        if (address(indexPools).code.length == 0) {
            revert MissingIndexPools();
        }
        vm.startBroadcast();
        adapter = new UniswapVenueAdapter(indexPools);
        vm.stopBroadcast();
        console2.log("UNISWAP_VENUE_ADAPTER", address(adapter));
        console2.log("Liquidity's manager must approve this adapter on IndexPools.");
        console2.log("Then approve V2 factories and register qualifying pairs.");
    }
}
