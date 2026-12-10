// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice `exit` refuses to defer another pool's share: deferred inner shares would sit in
/// the pools contract earning the inner pool's fees for no one until `claim`.
contract IndexPoolsDeferShareTest is IndexPoolsNestedWorld {
    function testDeferringInnerShareReverts() public {
        (, uint256 idA, address shareB,) = _nestedPair(100_000, 2e23, 2e23);
        vm.expectRevert(IndexPoolsState.ShareDeferred.selector);
        pools.exit(idA, 1e23, _zeros(2), _one(shareB), FAR);
        // Listed with the plain token too, it is still refused.
        address[] memory both = pools.tokens(idA);
        vm.expectRevert(IndexPoolsState.ShareDeferred.selector);
        pools.exit(idA, 1e23, _zeros(2), both, FAR);
    }

    function testDeferringPlainTokenOfNestedPoolStillWorks() public {
        (, uint256 idA, address shareB, address plain) = _nestedPair(100_000, 2e23, 2e23);
        uint256[] memory preview = pools.previewExit(idA, 1e23);
        uint256 plainOut = pools.tokens(idA)[0] == plain ? preview[0] : preview[1];
        uint256 shareOut = pools.tokens(idA)[0] == plain ? preview[1] : preview[0];
        uint256 plainBefore = ERC20(plain).balanceOf(address(this));
        uint256 shareBefore = ERC20(shareB).balanceOf(address(this));
        pools.exit(idA, 1e23, _zeros(2), _one(plain), FAR);
        assertEq(pools.deferred(address(this), plain), plainOut);
        assertEq(ERC20(plain).balanceOf(address(this)), plainBefore);
        assertEq(ERC20(shareB).balanceOf(address(this)), shareBefore + shareOut, "share paid");
        assertEq(pools.claim(plain), plainOut);
        assertEq(ERC20(plain).balanceOf(address(this)), plainBefore + plainOut);
        assertEq(pools.deferred(address(this), plain), 0);
    }

    function testPlainPoolDeferUnaffected() public {
        uint256 id = _pool(_pair(18, 18), _equal(2), 100_000, address(0), 0);
        address[] memory list = pools.tokens(id);
        uint256[] memory preview = pools.previewExit(id, 1e20);
        uint256 before0 = ERC20(list[0]).balanceOf(address(this));
        pools.exit(id, 1e20, _zeros(2), list, FAR);
        assertEq(pools.deferred(address(this), list[0]), preview[0]);
        assertEq(pools.deferred(address(this), list[1]), preview[1]);
        address to = makeAddr("to");
        assertEq(pools.claim(list[1], to), preview[1]);
        assertEq(ERC20(list[1]).balanceOf(to), preview[1]);
        assertEq(pools.claim(list[0]), preview[0]);
        assertEq(ERC20(list[0]).balanceOf(address(this)), before0 + preview[0]);
    }

    function _one(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }
}
