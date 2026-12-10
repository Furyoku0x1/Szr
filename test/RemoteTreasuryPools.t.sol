// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { RecordingAdapter } from "./RemoteTreasuryBridge.t.sol";
import { RemoteWorld } from "./utils/RemoteWorld.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";

/// @dev A pools contract that names the treasury being built as `protocol` and answers a zero
/// `liquidity`, so the base's checks pass with a zero authority and the remote treasury's own
/// check is reached.
contract ZeroLiquidityPools {
    address public protocol;

    function setProtocol(address protocol_) external {
        protocol = protocol_;
    }

    function liquidity() external pure returns (address) {
        return address(0);
    }
}

/// @dev The remote treasury on the shared pools: a zero authority, and a protocol cut paid
/// in an inner pool's share that is exited or sold through the outer pool, then bridged.
contract RemoteTreasuryPoolsTest is RemoteWorld {
    RecordingAdapter internal adapter;
    uint256 internal idB;
    address internal shareB;
    uint256 internal idA;
    address internal shareA;

    function setUp() public override {
        super.setUp();
        adapter = new RecordingAdapter();
        treasury.setAdapter(address(adapter), true);
    }

    function test_aZeroAuthorityIsRefused() public {
        ZeroLiquidityPools fake = new ZeroLiquidityPools();
        fake.setProtocol(vm.computeCreateAddress(address(maker), vm.getNonce(address(maker))));
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAddress.selector);
        maker.make(
            ISzrLiquidity(address(0)),
            manager,
            address(weth),
            IMetricFactory(address(0)),
            ITreasuryPools(address(fake)),
            home,
            HOME_CHAIN
        );
    }

    /// Inner pool B of usdg and coin; outer pool A of B's share and usdg. Selling B's share
    /// into A leaves a cut in B's share, which `payProtocol` sends to the treasury.
    function _shareCut() internal returns (uint256 paid) {
        (idB, shareB) = _indexPool(address(usdg), address(coin));
        (address low, address high) = _sorted(shareB, address(usdg));
        address[] memory list = new address[](2);
        list[0] = low;
        list[1] = high;
        uint256[] memory weights = new uint256[](2);
        weights[0] = 0.5e18;
        weights[1] = 0.5e18;
        idA = pools.create("O", "O", list, weights, FEE, address(0));
        usdg.mint(address(this), 100_000e18);
        usdg.approve(address(pools), type(uint256).max);
        IndexShare(shareB).approve(address(pools), type(uint256).max);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100_000e18;
        amounts[1] = 100_000e18;
        pools.start(idA, amounts, 1e24, FAR);
        shareA = pools.pool(idA).share;
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(idA, shareB, address(usdg), 1_000e18, true, 0);
        for (uint256 index; index < 4; index++) {
            pools.swap(steps, address(this), FAR);
        }
        paid = pools.payProtocol(shareB);
        assertGt(paid, 0);
        assertEq(IndexShare(shareB).balanceOf(address(treasury)), paid, "the cut is here");
    }

    function test_aShareCutIsRefusedByBridgeThenExitedAndBridged() public {
        uint256 paid = _shareCut();
        vm.expectRevert(TreasuryPoolsRoutes.ShareInput.selector);
        treasury.bridge(address(adapter), shareB, paid, 0, "", FAR);
        treasury.exitIndex(idB, paid, new uint256[](2), new address[](0), FAR);
        assertEq(IndexShare(shareB).balanceOf(address(treasury)), 0);
        uint256 plain = usdg.balanceOf(address(treasury));
        assertGt(plain, 0);
        assertGt(coin.balanceOf(address(treasury)), 0);
        treasury.bridge(address(adapter), address(usdg), plain, 0, "", FAR);
        assertEq(usdg.balanceOf(adapter.SINK()), plain);
    }

    function test_aShareCutSoldThroughTheOuterPoolIsBridged() public {
        uint256 paid = _shareCut();
        uint256 got = treasury.convert(shareB, paid, _indexRoute(shareA, address(usdg)), 1, FAR);
        assertGt(got, 0);
        assertEq(IndexShare(shareB).balanceOf(address(treasury)), 0);
        assertEq(IndexShare(shareB).allowance(address(treasury), address(pools)), 0);
        treasury.bridge(address(adapter), address(usdg), got, 0, "", FAR);
        assertEq(usdg.balanceOf(adapter.SINK()), got);
    }
}
