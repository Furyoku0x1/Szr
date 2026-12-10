// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ISzrLiquidity } from "../src/interfaces/ISzrModules.sol";
import { IndexMath } from "../src/index/IndexMath.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexPoolFactory } from "../src/index/IndexPoolFactory.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IndexPoolsWorld } from "./utils/IndexPoolsWorld.sol";

/// @notice Differential tests checking `IndexPools` against the frozen `IndexPool` across
/// fuzzed 2..8 token configurations, weights, decimals, fees and starting balances.
contract IndexPoolsDifferentialTest is IndexPoolsWorld {
    using FixedPointMathLib for uint256;

    struct Setup {
        IndexPool legacy;
        uint256 id;
        address[] list;
        uint256[] weights;
        uint256 fee;
    }

    IndexPoolFactory internal factory;

    function setUp() public override {
        super.setUp();
        factory = new IndexPoolFactory(ISzrLiquidity(address(liquidity)), protocol);
    }

    function testFuzzSwapExactInBothWays(
        uint256 seed,
        uint256 feeRaw,
        uint256 tradeFrac1,
        uint256 tradeFrac2
    ) public {
        Setup memory s = _buildBoth(seed, feeRaw);
        uint256 count = s.list.length;
        uint256 i = uint256(keccak256(abi.encode(seed, "i"))) % count;
        uint256 j = (i + 1 + (uint256(keccak256(abi.encode(seed, "j"))) % (count - 1))) % count;

        uint256 snap = vm.snapshotState();
        _checkExactIn(s, i, j, bound(tradeFrac1, 1e14, 20e16));
        vm.revertToState(snap);
        _checkExactIn(s, j, i, bound(tradeFrac2, 1e14, 20e16));
    }

    function testFuzzSwapExactOutBothWays(
        uint256 seed,
        uint256 feeRaw,
        uint256 tradeFrac1,
        uint256 tradeFrac2
    ) public {
        Setup memory s = _buildBoth(seed, feeRaw);
        uint256 count = s.list.length;
        uint256 i = uint256(keccak256(abi.encode(seed, "i"))) % count;
        uint256 j = (i + 1 + (uint256(keccak256(abi.encode(seed, "j"))) % (count - 1))) % count;

        uint256 snap = vm.snapshotState();
        _checkExactOut(s, i, j, bound(tradeFrac1, 1e14, 10e16));
        vm.revertToState(snap);
        _checkExactOut(s, j, i, bound(tradeFrac2, 1e14, 10e16));
    }

    function testFuzzJoinAndExitIdentical(
        uint256 seed,
        uint256 feeRaw,
        uint256 joinRaw,
        uint256 exitFrac
    ) public {
        Setup memory s = _buildBoth(seed, feeRaw);
        uint256 supply = s.legacy.totalSupply();
        uint256 joinShares = bound(joinRaw, 1, supply * 5);

        uint256[] memory legPreviewIn = s.legacy.previewJoin(joinShares);
        uint256[] memory sinPreviewIn = pools.previewJoin(s.id, joinShares);
        _assertArrayEq(sinPreviewIn, legPreviewIn);

        uint256[] memory beforeLeg = _snapshotBalances(s.list, address(s.legacy));
        uint256[] memory beforeSin = _snapshotBalances(s.list, address(pools));
        s.legacy.join(joinShares, _maxes(s.list.length), FAR);
        pools.join(s.id, joinShares, _maxes(s.list.length), FAR);
        _assertDeltasEq(s.list, address(s.legacy), beforeLeg, address(pools), beforeSin);
        _assertArrayEq(pools.balances(s.id), s.legacy.balances());

        uint256 maxExit = s.legacy.balanceOf(address(this));
        uint256 exitShares = bound(exitFrac, 1, maxExit);
        uint256[] memory legPreviewOut = s.legacy.previewExit(exitShares);
        uint256[] memory sinPreviewOut = pools.previewExit(s.id, exitShares);
        _assertArrayEq(sinPreviewOut, legPreviewOut);

        s.legacy.exit(exitShares, _zeros(s.list.length), _none(), FAR);
        pools.exit(s.id, exitShares, _zeros(s.list.length), _none(), FAR);
        _assertArrayEq(pools.balances(s.id), s.legacy.balances());
        assertEq(pools.totalSupply(s.id), s.legacy.totalSupply());
    }

    function _checkExactIn(Setup memory s, uint256 idxIn, uint256 idxOut, uint256 frac)
        internal
    {
        uint256[] memory startBals = s.legacy.balances();
        uint256 amount = startBals[idxIn].mulWad(frac);
        if (amount == 0) amount = 1;

        // Skip cases where extreme weights push the exact-in output over MAX_OUT_RATIO;
        // verify the singleton reverts identically when the legacy pool does.
        try s.legacy.quoteSwap(s.list[idxIn], s.list[idxOut], amount, true) returns (
            uint256, uint256
        ) { }
        catch (bytes memory reason) {
            vm.expectRevert(reason);
            pools.quoteSwap(s.id, s.list[idxIn], s.list[idxOut], amount, true);
            return;
        }

        (uint256 legIn, uint256 legOut) =
            s.legacy.swap(s.list[idxIn], s.list[idxOut], amount, true, 0, address(this), FAR);
        (uint256 sinIn, uint256 sinOut) =
            _swapSingle(s.id, s.list[idxIn], s.list[idxOut], amount, true);

        assertEq(sinIn, legIn, "exactIn amountIn");
        assertEq(sinOut, legOut, "exactIn amountOut");

        uint256 paidFee = amount.mulWadUp(s.fee);
        uint256 cut = paidFee * pools.PROTOCOL_CUT_BPS() / 10_000;
        _assertSwapPost(s, idxIn, idxOut, paidFee - cut);
    }

    function _checkExactOut(Setup memory s, uint256 idxIn, uint256 idxOut, uint256 frac)
        internal
    {
        uint256[] memory startBals = s.legacy.balances();
        uint256 amount = startBals[idxOut].mulWad(frac);
        if (amount == 0) amount = 1;

        // Skip cases where extreme weights push the exact-out input over MAX_IN_RATIO;
        // verify the singleton reverts identically when the legacy pool does.
        try s.legacy.quoteSwap(s.list[idxIn], s.list[idxOut], amount, false) returns (
            uint256, uint256
        ) { }
        catch (bytes memory reason) {
            vm.expectRevert(reason);
            pools.quoteSwap(s.id, s.list[idxIn], s.list[idxOut], amount, false);
            return;
        }

        (uint256 legIn, uint256 legOut) =
            s.legacy.swap(s.list[idxIn], s.list[idxOut], amount, false, FAR, address(this), FAR);
        (uint256 sinIn, uint256 sinOut) =
            _swapSingle(s.id, s.list[idxIn], s.list[idxOut], amount, false);

        assertEq(sinIn, legIn, "exactOut amountIn");
        assertEq(sinOut, legOut, "exactOut amountOut");
        _assertSwapPost(
            s, idxIn, idxOut, _exactOutHolderFee(s, startBals, idxIn, idxOut, amount)
        );
    }

    function _assertSwapPost(Setup memory s, uint256 idxIn, uint256 idxOut, uint256 holderFee)
        internal
        view
    {
        uint256[] memory legAfter = s.legacy.balances();
        uint256[] memory sinAfter = pools.balances(s.id);
        assertEq(legAfter[idxIn] - sinAfter[idxIn], holderFee, "stored[in] diff");
        assertEq(sinAfter[idxOut], legAfter[idxOut], "stored[out]");
        assertEq(pools.owed(s.list[idxIn]), s.legacy.owed(s.list[idxIn]), "owed");
    }

    function _exactOutHolderFee(
        Setup memory s,
        uint256[] memory startBals,
        uint256 idxIn,
        uint256 idxOut,
        uint256 amountOut
    ) internal view returns (uint256) {
        uint256 scaleIn = 10 ** (18 - IndexToken(s.list[idxIn]).decimals());
        uint256 scaleOut = 10 ** (18 - IndexToken(s.list[idxOut]).decimals());
        uint256 needed = IndexMath.inGivenExactOut(
            startBals[idxIn] * scaleIn,
            s.weights[idxIn],
            startBals[idxOut] * scaleOut,
            s.weights[idxOut],
            amountOut * scaleOut
        );
        uint256 net = IndexMath.fromWadUp(needed, scaleIn);
        uint256 paidFee = net.fullMulDivUp(s.fee, 1e18 - s.fee);
        uint256 cut = paidFee * pools.PROTOCOL_CUT_BPS() / 10_000;
        return paidFee - cut;
    }

    function _buildBoth(uint256 seed, uint256 feeRaw) internal returns (Setup memory s) {
        uint256 count = 2 + (seed % 7);
        uint8[] memory places = new uint8[](count);
        for (uint256 i; i < count; i++) {
            places[i] = uint8(uint256(keccak256(abi.encode(seed, "dec", i))) % 19);
        }
        s.list = _tokens(places);
        s.weights = _randomWeights(seed, count);
        s.fee = bound(feeRaw, pools.MIN_SWAP_FEE(), pools.MAX_SWAP_FEE());

        s.legacy =
            IndexPool(factory.create("Index", "IDX", s.list, s.weights, s.fee, address(0), 0));
        s.id = pools.create("Index", "IDX", s.list, s.weights, s.fee, address(0), 0);

        uint256[] memory amounts = new uint256[](count);
        for (uint256 i; i < count; i++) {
            uint256 units =
                10_000 + (uint256(keccak256(abi.encode(seed, "bal", i))) % 1_000_000);
            amounts[i] = units * (10 ** IndexToken(s.list[i]).decimals());
            IndexToken(s.list[i]).mint(address(this), amounts[i] * 20);
            IndexToken(s.list[i]).approve(address(s.legacy), type(uint256).max);
            IndexToken(s.list[i]).approve(address(pools), type(uint256).max);
        }
        uint256 shares = 1e14 + (uint256(keccak256(abi.encode(seed, "shares"))) % 1e22);
        s.legacy.start(amounts, shares, FAR);
        pools.start(s.id, amounts, shares, FAR);
    }

    function _randomWeights(uint256 seed, uint256 count)
        internal
        pure
        returns (uint256[] memory weights)
    {
        weights = new uint256[](count);
        uint256 remaining = 1e18 - count * 1e16;
        for (uint256 i; i < count - 1; i++) {
            uint256 share = uint256(keccak256(abi.encode(seed, "w", i))) % (remaining + 1);
            weights[i] = 1e16 + share;
            remaining -= share;
        }
        weights[count - 1] = 1e16 + remaining;
    }

    function _snapshotBalances(address[] memory list, address who)
        internal
        view
        returns (uint256[] memory bals)
    {
        bals = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            bals[i] = _balanceOf(list[i], who);
        }
    }

    function _assertDeltasEq(
        address[] memory list,
        address leg,
        uint256[] memory beforeLeg,
        address sin,
        uint256[] memory beforeSin
    ) internal view {
        for (uint256 i; i < list.length; i++) {
            assertEq(
                _balanceOf(list[i], sin) - beforeSin[i],
                _balanceOf(list[i], leg) - beforeLeg[i],
                "join transfer delta"
            );
        }
    }

    function _assertArrayEq(uint256[] memory a, uint256[] memory b) internal pure {
        assertEq(a.length, b.length);
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i]);
        }
    }
}
