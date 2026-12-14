// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";
import { DeployUniswapVenueAdapter } from "../script/DeployUniswapVenueAdapter.s.sol";
import {
    IIndexPoolsVenueAccess,
    UniswapVenueAdapter
} from "../src/index/venues/UniswapVenueAdapter.sol";

/// @dev The script runs in simulation only; nothing here broadcasts.
contract DeployUniswapVenueAdapterScriptTest is IndexPoolsWorld {
    DeployUniswapVenueAdapter internal script;

    function setUp() public override {
        super.setUp();
        script = DeployUniswapVenueAdapter(
            deployCode("DeployUniswapVenueAdapter.s.sol:DeployUniswapVenueAdapter")
        );
    }

    function test_deploysAnAdapterForThePools() public {
        // With no key given, the broadcaster is Foundry's default sender.
        uint64 nonce = vm.getNonce(DEFAULT_SENDER);
        UniswapVenueAdapter adapter = script.run(IIndexPoolsVenueAccess(address(pools)));
        assertEq(vm.getNonce(DEFAULT_SENDER), nonce + 1, "one creation");
        assertEq(address(adapter), vm.computeCreateAddress(DEFAULT_SENDER, nonce));
        assertEq(address(adapter.indexPools()), address(pools));
        assertEq(adapter.protocol(), pools.protocol());
        assertEq(adapter.protocol(), protocol);
        // Nothing is approved by the deploy: the manager does that afterwards.
        assertFalse(pools.isAdapter(address(adapter)));
    }

    function test_refusesIndexPoolsWithoutCode() public {
        vm.expectRevert(DeployUniswapVenueAdapter.MissingIndexPools.selector);
        script.run(IIndexPoolsVenueAccess(makeAddr("codeless")));
    }
}
