// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexWorld } from "./utils/IndexWorld.sol";

/// @notice Constructor rules the factory never reaches, checked on a pool deployed directly.
contract IndexPoolGapsConstructionTest is IndexWorld {
    address internal someHook = makeAddr("some hook");
    address[] internal list;

    function setUp() public override {
        super.setUp();
        list = _tokens(_same(18, 2));
    }

    function _direct(
        uint256[] memory weights,
        address protocol_,
        address hook,
        uint32 gas,
        bool approved,
        address creator
    ) internal returns (IndexPool) {
        return new IndexPool(
            "I", "I", list, weights, FEE, protocol_, hook, gas, approved, creator
        );
    }

    /// More weights than tokens is refused even when the first ones sum to one.
    function testRefusesMoreWeightsThanTokens() public {
        uint256[] memory three = new uint256[](3);
        three[0] = 5e17;
        three[1] = 5e17;
        three[2] = 1e17;
        vm.expectRevert(IndexPool.LengthMismatch.selector);
        _direct(three, protocol, address(0), 0, false, address(this));
    }

    function testRefusesZeroProtocolAndCreator() public {
        vm.expectRevert(IndexPool.ZeroAddress.selector);
        _direct(_equal(2), address(0), address(0), 0, false, address(this));
        vm.expectRevert(IndexPool.ZeroAddress.selector);
        _direct(_equal(2), protocol, address(0), 0, false, address(0));
    }

    /// Without a hook the pool records no hook gas and no approval, whatever it was given.
    function testNoHookMeansNoGasAndNoApproval() public {
        IndexPool pool = _direct(_equal(2), protocol, address(0), 5000, true, address(this));
        assertEq(pool.hookGas(), 0, "gas");
        assertFalse(pool.hookApproved(), "approved");
        pool = _direct(_equal(2), protocol, someHook, 5000, true, address(this));
        assertEq(pool.hookGas(), 5000);
        assertTrue(pool.hookApproved());
    }
}
