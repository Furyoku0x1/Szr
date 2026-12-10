// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IBridgeAdapter } from "../src/treasury/IBridgeAdapter.sol";
import { RemoteTreasury } from "../src/treasury/RemoteTreasury.sol";
import { TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";

/// @dev A token anyone can take from anyone, to stand for an adapter that pulls more than it
/// was sent.
contract SeizableAsset is TestAsset {
    function seize(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @dev An adapter that records its call and passes the tokens to a sink. Modes: 0 passes all
/// on; 1 keeps one unit; 2 passes all on and seizes one more from the caller; 3 passes all
/// on and sends the ether it was given back to the caller, as a refund.
contract RecordingAdapter is IBridgeAdapter {
    address public constant SINK = address(0x51AC);
    uint8 public mode;
    address public token;
    uint256 public amount;
    address public recipient;
    uint256 public chainId;
    address public refundTo;
    bytes public data;
    uint256 public value;
    uint256 public held;

    function setMode(uint8 mode_) external {
        mode = mode_;
    }

    function bridge(
        address token_,
        uint256 amount_,
        address recipient_,
        uint256 chainId_,
        address refundTo_,
        bytes calldata data_
    ) external payable {
        token = token_;
        amount = amount_;
        recipient = recipient_;
        chainId = chainId_;
        refundTo = refundTo_;
        data = data_;
        value = msg.value;
        held = TestAsset(token_).balanceOf(address(this));
        TestAsset(token_).transfer(SINK, mode == 1 ? amount_ - 1 : amount_);
        if (mode == 2) SeizableAsset(token_).seize(msg.sender, 1);
        if (mode == 3) {
            (bool ok,) = msg.sender.call{ value: msg.value }("");
            require(ok);
        }
    }
}

contract RemoteTreasuryBridgeTest is RemoteWorld {
    event Bridged(
        address indexed adapter, address indexed token, uint256 amount, uint256 nativeFee
    );

    RecordingAdapter internal adapter;

    function setUp() public override {
        super.setUp();
        adapter = new RecordingAdapter();
        treasury.setAdapter(address(adapter), true);
    }

    function test_anUnregisteredAdapterReverts() public {
        coin.mint(address(treasury), 10e18);
        address stranger = address(new RecordingAdapter());
        vm.expectRevert(RemoteTreasury.NotAdapter.selector);
        treasury.bridge(stranger, address(coin), 10e18, 0, "", FAR);
    }

    function test_theAdapterGetsExactlyTheAmountAndTheImmutables() public {
        coin.mint(address(treasury), 25e18);
        vm.expectEmit(true, true, false, true);
        emit Bridged(address(adapter), address(coin), 10e18, 0);
        treasury.bridge(address(adapter), address(coin), 10e18, 0, hex"c0ffee", FAR);
        assertEq(adapter.held(), 10e18, "exactly the amount arrived");
        assertEq(adapter.token(), address(coin));
        assertEq(adapter.amount(), 10e18);
        assertEq(adapter.recipient(), home, "the home treasury");
        assertEq(adapter.chainId(), HOME_CHAIN, "the home chain");
        assertEq(adapter.refundTo(), address(treasury), "refunds come back here");
        assertEq(adapter.data(), hex"c0ffee");
        assertEq(coin.balanceOf(address(treasury)), 15e18, "fell by the amount");
        assertEq(coin.balanceOf(adapter.SINK()), 10e18);
        assertEq(coin.balanceOf(address(adapter)), 0);
        assertEq(coin.allowance(address(treasury), address(adapter)), 0, "no approval");
    }

    function test_theNativeFeeIsUnwrappedWethAndArrivesAsValue() public {
        coin.mint(address(treasury), 10e18);
        weth.mint(address(treasury), 3e18);
        vm.deal(address(weth), 100e18);
        treasury.bridge(address(adapter), address(coin), 10e18, 1e18, "", FAR);
        assertEq(adapter.value(), 1e18, "msg.value");
        assertEq(address(adapter).balance, 1e18);
        assertEq(weth.balanceOf(address(treasury)), 2e18, "WETH fell by the fee");
        assertEq(address(treasury).balance, 0);
    }

    function test_whenTheTokenIsWethItFallsByTheAmountAndTheFee() public {
        weth.mint(address(treasury), 10e18);
        treasury.bridge(address(adapter), address(weth), 6e18, 1e18, "", FAR);
        assertEq(weth.balanceOf(address(treasury)), 3e18);
        assertEq(weth.balanceOf(adapter.SINK()), 6e18);
    }

    function test_aRefundInEtherIsKeptAndWrappedLater() public {
        adapter.setMode(3);
        coin.mint(address(treasury), 10e18);
        weth.mint(address(treasury), 1e18);
        treasury.bridge(address(adapter), address(coin), 10e18, 1e18, "", FAR);
        assertEq(address(treasury).balance, 1e18, "the refund is not stranded");
        treasury.wrapEther();
        assertEq(weth.balanceOf(address(treasury)), 1e18);
    }

    function test_anAdapterThatKeepsPartRevertsAndKeepsNothing() public {
        adapter.setMode(1);
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(RemoteTreasury.AdapterKeptFunds.selector);
        treasury.bridge(address(adapter), address(coin), 10e18, 0, "", FAR);
    }

    function test_anAdapterThatPullsMoreReverts() public {
        SeizableAsset seizable = new SeizableAsset();
        adapter.setMode(2);
        seizable.mint(address(treasury), 10e18);
        vm.expectRevert(RemoteTreasury.BalanceMismatch.selector);
        treasury.bridge(address(adapter), address(seizable), 5e18, 0, "", FAR);
    }

    function test_bridgingAnIndexShareRevertsShareInput() public {
        (, address share) = _indexPool(address(usdg), address(coin));
        IndexShare(share).transfer(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.bridge(address(adapter), share, 1e18, 0, "", FAR);
    }

    function test_bridgeChecks() public {
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAmount.selector);
        treasury.bridge(address(adapter), address(coin), 0, 0, "", FAR);
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        treasury.bridge(address(adapter), address(0), 1, 0, "", FAR);
        vm.warp(1000);
        vm.expectRevert(TreasuryPoolsRoutes.DeadlinePassed.selector);
        treasury.bridge(address(adapter), address(coin), 1, 0, "", 999);
    }

    function test_theIndexPoolsCutArrivesHere() public {
        (uint256 id,) = _indexPool(address(usdg), address(coin));
        usdg.approve(address(pools), type(uint256).max);
        coin.approve(address(pools), type(uint256).max);
        IndexPools.Step[] memory forward = new IndexPools.Step[](1);
        IndexPools.Step[] memory back = new IndexPools.Step[](1);
        forward[0] = IndexPools.Step(id, address(usdg), address(coin), 1_000e18, true, 0);
        back[0] = IndexPools.Step(id, address(coin), address(usdg), 1_000e18, true, 0);
        for (uint256 index; index < 4; index++) {
            pools.swap(forward, address(this), FAR);
            pools.swap(back, address(this), FAR);
        }
        uint256 cut = pools.owed(address(coin));
        assertGt(cut, 0, "a cut is owed");
        pools.payProtocol(address(coin));
        assertEq(coin.balanceOf(address(treasury)), cut, "it arrived");
    }
}
