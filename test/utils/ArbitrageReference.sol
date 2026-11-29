// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { SwapMath } from "v4-core/libraries/SwapMath.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { ProtocolFeeLibrary } from "v4-core/libraries/ProtocolFeeLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @dev An optimum for a cycle of legs, each inside one range, computed apart from the hook
/// (docs/specs/hook-logic-properties.md, P6). It shares nothing with `SizingWalk`.
///
/// A leg in one range with fee `f` is the curve out = g*R_out*x / (R_in + g*x) on the pool's
/// virtual reserves (g = 1 - f). Such a curve is x -> k*x / (1 + n*x), and a chain of them is
/// another with k = k1*k2 and n = n1 + n2*k1. Profit k*x/(1+n*x) - c*x is largest where
/// k / (1+n*x)^2 = c, so x = (sqrt(k/c) - 1) / n. That size is then run through v4's own
/// `SwapMath.computeSwapStep` leg by leg, so the profit the caller sees has v4's fees and
/// rounding, not the model's. A leg that is Core's redemption is the cost side: the cycle
/// owes `x` of the start token, and Core wants `ceil(x * supply / backing)` SZR for it.
library ArbitrageReference {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// One swap inside a single range: where the pool stands, and the direction.
    struct Leg {
        uint160 sqrtPrice;
        uint128 liquidity;
        uint24 swapFee;
        bool zeroForOne;
    }

    uint256 internal constant WAD = 1e18;
    /// `n` is kept per wei, scaled so that pools of 1e30 reserves still have digits.
    uint256 internal constant SCALE = 1e48;

    /// A pool as it stands now, to be swapped with `input` going in.
    function legOf(IPoolManager manager, PoolKey memory key, address input)
        internal
        view
        returns (Leg memory leg)
    {
        (uint160 price,, uint24 protocolFee, uint24 lpFee) = manager.getSlot0(key.toId());
        leg.sqrtPrice = price;
        leg.liquidity = manager.getLiquidity(key.toId());
        leg.zeroForOne = Currency.unwrap(key.currency0) == input;
        uint16 protocol = leg.zeroForOne
            ? ProtocolFeeLibrary.getZeroForOneFee(protocolFee)
            : ProtocolFeeLibrary.getOneForZeroFee(protocolFee);
        leg.swapFee = ProtocolFeeLibrary.calculateSwapFee(protocol, lpFee);
    }

    /// What `leg` pays out for `amountIn`, as v4 computes it.
    function quote(Leg memory leg, uint256 amountIn) internal pure returns (uint256 out) {
        uint160 target =
            leg.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        (,, out,) = SwapMath.computeSwapStep(
            leg.sqrtPrice, target, leg.liquidity, -int256(amountIn), leg.swapFee
        );
    }

    /// What the chain pays out for `amountIn`, each leg's whole output going into the next.
    function run(Leg[] memory legs, uint256 amountIn) internal pure returns (uint256 out) {
        out = amountIn;
        for (uint256 index; index < legs.length; index++) {
            if (out == 0) return 0;
            out = quote(legs[index], out);
        }
    }

    /// The size that maximises `out - ceil(size * costNum / costDen)`, and the profit v4's
    /// amounts give at it. Zero for both if no size pays.
    function best(Leg[] memory legs, uint256 costNum, uint256 costDen)
        internal
        pure
        returns (uint256 size, uint256 profit)
    {
        (uint256 k, uint256 n) = _curve(legs);
        uint256 cost = FixedPointMathLib.fullMulDiv(costNum, WAD, costDen);
        uint256 ratio = FixedPointMathLib.fullMulDiv(k, WAD, cost);
        uint256 root = FixedPointMathLib.sqrt(ratio * WAD);
        if (root <= WAD) return (0, 0);
        size = FixedPointMathLib.fullMulDiv(root - WAD, SCALE, WAD * n);
        if (size == 0) return (0, 0);
        uint256 out = run(legs, size);
        uint256 owed = FixedPointMathLib.fullMulDivUp(size, costNum, costDen);
        if (out > owed) profit = out - owed;
    }

    /// A plain cycle: it ends owing what it started with.
    function best(Leg[] memory legs) internal pure returns (uint256 size, uint256 profit) {
        return best(legs, 1, 1);
    }

    function _curve(Leg[] memory legs) private pure returns (uint256 k, uint256 n) {
        k = WAD;
        for (uint256 index; index < legs.length; index++) {
            (uint256 legK, uint256 legN) = _legCurve(legs[index]);
            n += FixedPointMathLib.fullMulDiv(legN, k, WAD);
            k = FixedPointMathLib.fullMulDiv(k, legK, WAD);
        }
    }

    /// One leg's `k` (output per input at the margin, after the fee) and `n` (the fee-kept
    /// share over the input reserve).
    function _legCurve(Leg memory leg) private pure returns (uint256 k, uint256 n) {
        uint256 keep = 1e6 - leg.swapFee;
        uint256 square = FixedPointMathLib.fullMulDiv(leg.sqrtPrice, leg.sqrtPrice, 1 << 64);
        uint256 price = FixedPointMathLib.fullMulDiv(square, WAD, 1 << 128);
        uint256 reserveIn;
        if (leg.zeroForOne) {
            reserveIn = FixedPointMathLib.fullMulDiv(leg.liquidity, 1 << 96, leg.sqrtPrice);
            k = FixedPointMathLib.fullMulDiv(price, keep, 1e6);
        } else {
            reserveIn = FixedPointMathLib.fullMulDiv(leg.liquidity, leg.sqrtPrice, 1 << 96);
            k = FixedPointMathLib.fullMulDiv(
                FixedPointMathLib.fullMulDiv(1 << 128, WAD, square), keep, 1e6
            );
        }
        n = FixedPointMathLib.fullMulDiv(keep, SCALE, 1e6 * reserveIn);
    }
}
