// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { TreasuryWorld } from "./SzrTreasury.t.sol";
import { HostileMetric } from "./SzrTreasuryRoutes.t.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";

/// @dev The treasury takes ETH from anyone (some bridges deliver it without a call) and
/// `wrapEther` turns it into WETH. A v4 hop wraps what it took, never the balance.
contract SzrTreasuryEtherTest is TreasuryWorld {
    event EtherWrapped(uint256 amount);

    function test_etherFromAnySenderIsAccepted() public {
        vm.deal(alice, 4e18);
        vm.prank(alice);
        (bool ok,) = address(treasury).call{ value: 4e18 }("");
        assertTrue(ok);
        (ok,) = address(treasury).call{ value: 1e18 }("");
        assertTrue(ok);
        assertEq(address(treasury).balance, 5e18);
    }

    function test_anyoneWrapsTheWholeBalance() public {
        (bool ok,) = address(treasury).call{ value: 5e18 }("");
        assertTrue(ok);
        vm.expectEmit(false, false, false, true);
        emit EtherWrapped(5e18);
        vm.prank(alice);
        treasury.wrapEther();
        assertEq(address(treasury).balance, 0);
        assertEq(backing.balanceOf(address(treasury)), 5e18);
    }

    function test_wrapEtherIsRefusedMidHop() public {
        coin.mint(address(treasury), 10e18);
        HostileMetric hostile = new HostileMetric(address(coin), address(backing));
        metricFactory.register(address(hostile));
        hostile.aim(address(treasury), abi.encodeCall(treasury.wrapEther, ()));
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        treasury.back(
            address(coin), 10e18, _route(_metricHop(address(hostile), address(backing))), 0, FAR
        );
    }

    function test_donatedEtherDoesNotChangeAV4Hop() public {
        PoolKey memory pool = _v4Pool(address(0), address(coin));
        coin.mint(address(treasury), 100e18);
        uint256 snapshot = vm.snapshotState();
        _mark();
        (uint256 backed, uint256 fee) =
            treasury.back(address(coin), 100e18, _route(_v4Hop(pool, address(0))), 1, FAR);
        uint256 expected = backed + fee;
        vm.revertToState(snapshot);
        // The same hop with 7 ETH donated first.
        vm.deal(alice, 7e18);
        vm.prank(alice);
        (bool ok,) = address(treasury).call{ value: 7e18 }("");
        assertTrue(ok);
        vm.expectRevert(TreasuryRoutes.BelowMinimum.selector);
        treasury.back(
            address(coin), 100e18, _route(_v4Hop(pool, address(0))), expected + 1, FAR
        );
        _mark();
        (backed, fee) = treasury.back(
            address(coin), 100e18, _route(_v4Hop(pool, address(0))), expected, FAR
        );
        assertEq(backed + fee, expected, "the same output");
        assertEq(address(treasury).balance, 7e18, "the donation was not wrapped by the hop");
        assertEq(backing.balanceOf(address(treasury)), 0, "and none of it was backed");
    }

    function test_donatedEtherDoesNotChangeAHopThatSpendsEther() public {
        PoolKey memory native = _v4Pool(address(0), address(coin));
        PoolKey memory erc20 = _v4Pool(address(backing), address(coin));
        backing.mint(address(treasury), 100e18);
        uint256 snapshot = vm.snapshotState();
        _mark();
        (uint256 backed, uint256 fee) = treasury.back(
            address(backing),
            100e18,
            _route(_v4Hop(native, address(coin)), _v4Hop(erc20, address(backing))),
            1,
            FAR
        );
        uint256 expected = backed + fee;
        vm.revertToState(snapshot);
        vm.deal(alice, 7e18);
        vm.prank(alice);
        (bool ok,) = address(treasury).call{ value: 7e18 }("");
        assertTrue(ok);
        vm.expectRevert(TreasuryRoutes.BelowMinimum.selector);
        treasury.back(
            address(backing),
            100e18,
            _route(_v4Hop(native, address(coin)), _v4Hop(erc20, address(backing))),
            expected + 1,
            FAR
        );
        _mark();
        (backed, fee) = treasury.back(
            address(backing),
            100e18,
            _route(_v4Hop(native, address(coin)), _v4Hop(erc20, address(backing))),
            expected,
            FAR
        );
        assertEq(backed + fee, expected, "the same output");
        assertEq(address(treasury).balance, 7e18, "the donation is untouched");
    }
}
