// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { AcrossAdapter } from "../src/treasury/AcrossAdapter.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";

/// @dev The part of Across's SpokePool the adapter touches. It takes the call in its fallback
/// (the real `deposit` has twelve arguments), checks the selector of the live contract's
/// `deposit`, records the calldata and pulls the input token with `transferFrom`, as the real
/// one does. `pullLess` pulls one unit less than the deposit says.
contract MockSpokePool {
    bytes4 public constant DEPOSIT = 0xad5425c6;
    bytes public raw;
    uint256 public allowanceSeen;
    uint256 public calls;
    bool public pullLess;

    function setPullLess(bool on) external {
        pullLess = on;
    }

    /// Word `index` of the arguments (the dynamic message's offset and length included).
    function word(uint256 index) external view returns (bytes32 value) {
        bytes memory data = raw;
        assembly ("memory-safe") {
            value := mload(add(add(data, 36), mul(index, 32)))
        }
    }

    fallback() external payable {
        require(msg.sig == DEPOSIT, "selector");
        calls++;
        raw = msg.data;
        TestAsset token = TestAsset(address(uint160(uint256(this.word(2)))));
        uint256 amount = uint256(this.word(4));
        allowanceSeen = token.allowance(msg.sender, address(this));
        token.transferFrom(msg.sender, address(this), pullLess ? amount - 1 : amount);
    }
}

contract AcrossAdapterTest is RemoteWorld {
    MockSpokePool internal spoke;
    AcrossAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        spoke = new MockSpokePool();
        adapter = new AcrossAdapter(address(spoke));
        treasury.setAdapter(address(adapter), true);
    }

    function _data() internal pure returns (bytes memory) {
        return abi.encode(
            address(0xD0D0), uint256(99e18), uint32(1_700_000_000), uint32(1_700_021_600)
        );
    }

    function test_constructorNeedsASpokePoolWithCode() public {
        assertEq(adapter.spokePool(), address(spoke));
        vm.expectRevert(AcrossAdapter.MissingCode.selector);
        new AcrossAdapter(address(0xdead));
    }

    function test_theDepositCarriesTheRightArguments() public {
        coin.mint(address(treasury), 100e18);
        treasury.bridge(address(adapter), address(coin), 100e18, 0, _data(), FAR);
        assertEq(spoke.calls(), 1);
        assertEq(spoke.word(0), _b(address(treasury)), "depositor is refundTo");
        assertEq(spoke.word(1), _b(home), "the home treasury");
        assertEq(spoke.word(2), _b(address(coin)));
        assertEq(spoke.word(3), _b(address(0xD0D0)));
        assertEq(uint256(spoke.word(4)), 100e18);
        assertEq(uint256(spoke.word(5)), 99e18);
        assertEq(uint256(spoke.word(6)), HOME_CHAIN);
        assertEq(spoke.word(7), bytes32(0), "no exclusive relayer");
        assertEq(uint256(spoke.word(8)), 1_700_000_000, "quote timestamp");
        assertEq(uint256(spoke.word(9)), 1_700_021_600, "fill deadline");
        assertEq(uint256(spoke.word(10)), 0, "no exclusivity");
        assertEq(uint256(spoke.word(12)), 0, "an empty message");
    }

    function _b(address account) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(account)));
    }

    function test_theApprovalIsExactAndResetAndNothingIsKept() public {
        coin.mint(address(treasury), 100e18);
        treasury.bridge(address(adapter), address(coin), 40e18, 0, _data(), FAR);
        assertEq(spoke.allowanceSeen(), 40e18, "exactly the amount");
        assertEq(coin.allowance(address(adapter), address(spoke)), 0, "reset");
        assertEq(coin.balanceOf(address(adapter)), 0, "nothing kept");
        assertEq(coin.balanceOf(address(spoke)), 40e18);
        assertEq(coin.balanceOf(address(treasury)), 60e18);
    }

    function test_aPoolThatPullsLessLeavesNoApprovalAndTheTreasuryReverts() public {
        spoke.setPullLess(true);
        coin.mint(address(treasury), 100e18);
        vm.expectRevert(RemoteTreasury.AdapterKeptFunds.selector);
        treasury.bridge(address(adapter), address(coin), 40e18, 0, _data(), FAR);
        // Called directly, the approval is still reset.
        coin.mint(address(adapter), 40e18);
        adapter.bridge(address(coin), 40e18, home, HOME_CHAIN, address(this), _data());
        assertEq(coin.allowance(address(adapter), address(spoke)), 0);
    }

    function test_etherSentToTheAdapterIsRefused() public {
        coin.mint(address(adapter), 1e18);
        vm.expectRevert(AcrossAdapter.NativeFeeNotUsed.selector);
        adapter.bridge{ value: 1 }(
            address(coin), 1e18, home, HOME_CHAIN, address(this), _data()
        );
    }
}
