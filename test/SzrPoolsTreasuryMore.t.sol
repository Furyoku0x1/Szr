// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FakePools, PoolsTreasuryWorld } from "./utils/PoolsTreasuryWorld.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ShortAsset } from "./SzrTreasuryRoutes.t.sol";
import { ClaimMinter } from "./RemoteTreasuryRedeem.t.sol";
import { HostileRouteHook } from "./LiquidityExtensionGaps.t.sol";
import { SzrPoolsTreasury } from "../src/treasury/SzrPoolsTreasury.sol";
import { ITreasuryPools, TreasuryPoolsRoutes } from "../src/treasury/TreasuryPoolsRoutes.sol";
import { SzrCore } from "../src/SzrCore.sol";
import { Liquidity } from "../src/Liquidity.sol";
import { FeeCollector } from "../src/FeeCollector.sol";
import { IMetricFactory } from "../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";

/// @dev `SzrPoolsTreasury` paths the other files leave out (`docs/specs/
/// index-pools-prelaunch-fixes.md`, Part 4): `redeem`, `wrapEther`, the errors
/// `InvalidDelta`, `TransferMismatch` and `NoActiveSupply`, the `Retired` event, and a
/// `back` whose team share rounds to zero.
contract SzrPoolsTreasuryMoreTest is PoolsTreasuryWorld {
    event Retired(address indexed tokenIn, uint256 amountIn, uint256 retired);
    event EtherWrapped(uint256 amount);
    event ClaimRedeemed(address indexed token, uint256 amount);

    function _claim(address token) internal view returns (uint256) {
        return manager.balanceOf(address(treasury), uint256(uint160(token)));
    }

    // ---------------------------------------------------------------- redeem

    function test_aStrangerRedeemsAnErc20Claim() public {
        ClaimMinter minter = new ClaimMinter(manager);
        coin.mint(address(minter), 40e18);
        minter.mint(address(treasury), address(coin), 40e18);
        vm.expectEmit(true, false, false, true, address(treasury));
        emit ClaimRedeemed(address(coin), 40e18);
        vm.prank(alice);
        assertEq(treasury.redeem(address(coin)), 40e18);
        assertEq(_claim(address(coin)), 0, "the claim is burnt");
        assertEq(coin.balanceOf(address(treasury)), 40e18, "the token is here");
        vm.expectRevert(TreasuryPoolsRoutes.ZeroAmount.selector);
        treasury.redeem(address(coin));
    }

    function test_anEtherClaimIsRedeemedAsWeth() public {
        ClaimMinter minter = new ClaimMinter(manager);
        uint256 held = backing.balanceOf(address(treasury));
        minter.mint{ value: 3e18 }(address(treasury), address(0), 3e18);
        assertEq(treasury.redeem(address(0)), 3e18);
        assertEq(_claim(address(0)), 0);
        assertEq(address(treasury).balance, 0, "wrapped");
        assertEq(backing.balanceOf(address(treasury)), held + 3e18);
    }

    // ---------------------------------------------------------------- wrapEther

    function test_anyoneWrapsAllTheEtherHeld() public {
        (bool ok,) = address(treasury).call{ value: 2e18 }("");
        assertTrue(ok, "ether accepted");
        vm.deal(address(treasury), 5e18);
        uint256 held = backing.balanceOf(address(treasury));
        vm.expectEmit(false, false, false, true, address(treasury));
        emit EtherWrapped(5e18);
        vm.prank(alice);
        treasury.wrapEther();
        assertEq(address(treasury).balance, 0);
        assertEq(backing.balanceOf(address(treasury)), held + 5e18);
    }

    // ---------------------------------------------------------------- v4 hop errors

    /// A v4 hook whose delta takes more of the output than the fill leaves the treasury
    /// owing output: the hop reverts and the input stays.
    function test_aV4HookLeavingTheOutputNegativeRevertsInvalidDelta() public {
        address at = address(uint160(0xE711 << 144 | 1 << 7 | 1 << 3));
        deployCodeTo(
            "LiquidityExtensionGaps.t.sol:HostileRouteHook", abi.encode(address(manager)), at
        );
        (address low, address high) = _sorted(address(coin), address(backing));
        PoolKey memory key =
            PoolKey(Currency.wrap(low), Currency.wrap(high), 3_000, 60, IHooks(at));
        manager.initialize(key, uint160(1 << 96));
        provider.modifyLiquidity(
            key,
            IPoolManager.ModifyLiquidityParams(
                TickMath.minUsableTick(60), TickMath.maxUsableTick(60), int256(10_000e18), 0
            ),
            ""
        );
        HostileRouteHook(at).configure(0, 20e18, false);
        coin.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.InvalidDelta.selector);
        treasury.back(address(coin), 10e18, _route(_v4Hop(key, address(backing))), 0, FAR);
        assertEq(coin.balanceOf(address(treasury)), 10e18);
    }

    /// A token that arrives short at the pool manager: its settle counts less than owed.
    function test_aV4SettleThatReceivesLessThanOwedRevertsTransferMismatch() public {
        ShortAsset short = new ShortAsset();
        short.mint(address(this), 100_000_000e18);
        short.approve(address(provider), type(uint256).max);
        PoolKey memory key = _v4Pool(address(short), address(backing));
        short.setShort(true);
        short.mint(address(treasury), 10e18);
        vm.expectRevert(TreasuryPoolsRoutes.TransferMismatch.selector);
        treasury.back(address(short), 10e18, _route(_v4Hop(key, address(backing))), 0, FAR);
    }

    // ---------------------------------------------------------------- Core's side

    /// A launched Core with no holders refuses a donation, so the WETH waits here.
    function test_backWithNoHoldersRevertsNoActiveSupply() public {
        TestAsset asset = new TestAsset();
        SzrCore fresh = SzrCore(
            deployCode(
                "SzrCore.sol:SzrCore",
                abi.encode(
                    address(asset),
                    uint256(1e12),
                    address(this),
                    SzrCore.AuctionConfig(4e12, 1, 200_000e18)
                )
            )
        );
        FeeCollector fees = new FeeCollector(fresh);
        Liquidity freshLiquidity = new Liquidity(fresh, fees, manager, address(this));
        fresh.initialize(address(freshLiquidity), address(fees));
        fresh.launch();
        FakePools fake = new FakePools(ISzrLiquidity(address(freshLiquidity)), address(0));
        SzrPoolsTreasury bare = maker.make(
            fresh,
            manager,
            IMetricFactory(address(metricFactory)),
            ITreasuryPools(address(fake))
        );
        asset.mint(address(bare), 100e18);
        vm.expectRevert(SzrCore.NoActiveSupply.selector);
        bare.back(address(asset), 100e18, _empty(), 0, FAR);
        assertEq(asset.balanceOf(address(bare)), 100e18);
    }

    function test_retireEmitsRetired() public {
        szrToken.transfer(address(treasury), 500e18);
        vm.expectEmit(true, false, false, true, address(treasury));
        emit Retired(address(szrToken), 500e18, 500e18);
        treasury.retire(address(szrToken), 500e18, _empty(), 500e18, FAR);
    }

    /// Three wei of WETH: the team's 33% rounds down to zero, nothing is sent to the
    /// beneficiary, and all of it backs Core.
    function test_backWhenTheTeamShareRoundsToZero() public {
        (uint256 backed, uint256 fee) = _back(backing, 3, _empty());
        assertEq(fee, 0);
        assertEq(backed, 3);
        _assertBacked(backed, fee);
    }
}
