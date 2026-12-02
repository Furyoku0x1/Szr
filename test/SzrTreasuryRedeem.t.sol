// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { TreasuryWorld } from "./SzrTreasury.t.sol";
import { ClaimMinter } from "./RemoteTreasuryRedeem.t.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { TreasuryRoutes } from "../src/treasury/TreasuryRoutes.sol";

/// @dev A token whose transfers can be switched off, as a paused one's are.
contract PausableAsset is TestAsset {
    bool public paused;

    function setPaused(bool on) external {
        paused = on;
    }

    function _beforeTokenTransfer(address, address, uint256) internal view override {
        require(!paused, "paused");
    }
}

/// @dev `SzrTreasury` redeems the claims the arbitrage hook mints to it, as `RemoteTreasury` does.
contract SzrTreasuryRedeemTest is TreasuryWorld {
    event ClaimRedeemed(address indexed token, uint256 amount);

    ClaimMinter internal minter;

    function setUp() public override {
        super.setUp();
        minter = new ClaimMinter(manager);
        coin.mint(address(minter), 100e18);
    }

    function _id(address token) internal view returns (uint256) {
        return manager.balanceOf(address(treasury), uint256(uint160(token)));
    }

    function test_aStrangerRedeemsAnErc20Claim() public {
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
        uint256 held = backing.balanceOf(address(treasury));
        minter.mint{ value: 3e18 }(address(treasury), address(0), 3e18);
        treasury.redeem(address(0));
        assertEq(_id(address(0)), 0);
        assertEq(address(treasury).balance, 0, "wrapped");
        assertEq(backing.balanceOf(address(treasury)), held + 3e18);
    }

    function test_aZeroClaimAndASecondCallRevert() public {
        vm.expectRevert(TreasuryRoutes.ZeroAmount.selector);
        treasury.redeem(address(coin));
        minter.mint(address(treasury), address(coin), 5e18);
        treasury.redeem(address(coin));
        vm.expectRevert(TreasuryRoutes.ZeroAmount.selector);
        treasury.redeem(address(coin));
    }

    function test_theCallbackRefuses64BytesOutsideARedeem() public {
        minter.mint(address(treasury), address(coin), 5e18);
        vm.prank(address(manager));
        vm.expectRevert(TreasuryRoutes.NotPool.selector);
        treasury.unlockCallback(abi.encode(bytes32(0), address(coin)));
        assertEq(_id(address(coin)), 5e18, "the claim is untouched");
    }

    function test_aTokenThatRevertsLeavesTheClaim() public {
        PausableAsset pausable = new PausableAsset();
        pausable.mint(address(minter), 10e18);
        minter.mint(address(treasury), address(pausable), 10e18);
        pausable.setPaused(true);
        vm.expectRevert();
        treasury.redeem(address(pausable));
        assertEq(_id(address(pausable)), 10e18, "the claim stays");
        pausable.setPaused(false);
        treasury.redeem(address(pausable));
        assertEq(pausable.balanceOf(address(treasury)), 10e18);
    }

    function test_backConvertsARedeemedToken() public {
        backing.mint(address(minter), 10e18);
        minter.mint(address(treasury), address(backing), 10e18);
        uint256 held = backing.balanceOf(address(treasury));
        treasury.redeem(address(backing));
        assertEq(backing.balanceOf(address(treasury)), held + 10e18);
        (uint256 backed, uint256 fee) = treasury.back(address(backing), 10e18, _empty(), 0, FAR);
        assertEq(backed + fee, 10e18, "all of it is split");
    }
}
