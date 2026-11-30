// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";

/// @dev Mints a pool-manager claim for `to`, as the arbitrage hook does when a `take` to its
/// protocol recipient fails: the amount is paid in, then minted instead of taken.
contract ClaimMinter is IUnlockCallback {
    IPoolManager internal immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    receive() external payable { }

    function mint(address to, address token, uint256 amount) external payable {
        manager.unlock(abi.encode(to, token, amount));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (address to, address token, uint256 amount) =
            abi.decode(data, (address, address, uint256));
        if (token == address(0)) {
            manager.settle{ value: amount }();
        } else {
            manager.sync(Currency.wrap(token));
            TestAsset(token).transfer(address(manager), amount);
            manager.settle();
        }
        manager.mint(to, uint256(uint160(token)), amount);
        return "";
    }
}

contract RemoteTreasuryRedeemTest is RemoteWorld {
    event ClaimRedeemed(address indexed token, uint256 amount);

    ClaimMinter internal minter;

    function setUp() public override {
        super.setUp();
        minter = new ClaimMinter(manager);
        coin.mint(address(minter), 100e18);
    }

    function _id(address token) internal view returns (uint256 claim) {
        return manager.balanceOf(address(treasury), uint256(uint160(token)));
    }

    function test_anErc20ClaimEndsAsTheToken() public {
        minter.mint(address(treasury), address(coin), 40e18);
        assertEq(_id(address(coin)), 40e18);
        vm.expectEmit(true, false, false, true);
        emit ClaimRedeemed(address(coin), 40e18);
        vm.prank(alice);
        assertEq(treasury.redeem(address(coin)), 40e18);
        assertEq(_id(address(coin)), 0, "the claim is burnt");
        assertEq(coin.balanceOf(address(treasury)), 40e18, "the token is here");
    }

    function test_anEtherClaimEndsAsWeth() public {
        minter.mint{ value: 3e18 }(address(treasury), address(0), 3e18);
        assertEq(_id(address(0)), 3e18);
        treasury.redeem(address(0));
        assertEq(_id(address(0)), 0);
        assertEq(address(treasury).balance, 0, "wrapped");
        assertEq(weth.balanceOf(address(treasury)), 3e18);
    }

    function test_donatedEtherIsNotWrappedByARedeem() public {
        minter.mint{ value: 3e18 }(address(treasury), address(0), 3e18);
        (bool ok,) = address(treasury).call{ value: 1e18 }("");
        assertTrue(ok);
        treasury.redeem(address(0));
        assertEq(weth.balanceOf(address(treasury)), 3e18, "only the claim");
        assertEq(address(treasury).balance, 1e18);
    }

    function test_aZeroClaimRevertsAndOnlyTheOwnClaimIsBurnt() public {
        vm.expectRevert(TreasuryRoutes.ZeroAmount.selector);
        treasury.redeem(address(coin));
        // A claim of someone else's is not touched.
        minter.mint(alice, address(coin), 5e18);
        vm.expectRevert(TreasuryRoutes.ZeroAmount.selector);
        treasury.redeem(address(coin));
        assertEq(manager.balanceOf(alice, uint256(uint160(address(coin)))), 5e18);
    }

    function test_aStrangerCannotOpenTheCallback() public {
        vm.expectRevert(TreasuryRoutes.NotPool.selector);
        treasury.unlockCallback(abi.encode(bytes32(0), address(coin)));
    }
}
