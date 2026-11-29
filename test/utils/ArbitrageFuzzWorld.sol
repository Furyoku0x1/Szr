// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MultiWorld } from "../ArbitrageMultiToken.t.sol";
import { TestAsset } from "./TestAsset.sol";
import { WrappingAsset } from "./ArbitrageNative.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev A seeded world generator on the real split hook (no probe etch), for the differential
/// gas fuzzer and any later property tool (docs/specs/hook-logic-properties.md, tool 2a). One
/// seed gives one world and one hooked swap, so a counterexample replays from its seed.
///
/// What a world holds: SZR's market (Core, its price from 0.1 to 10 times NAV, hooked and
/// hookless pools, up to three leaders a group, a second partner with its connecting pool), or
/// an outside market (groups of up to three leaders, up to three chosen tokens, a connector,
/// native ETH as a chosen token). Fees run from 0.01% to 1%, and pools start a little apart so
/// that gaps exist. Token order is the contract's: the default one, or SZR and the base sorted
/// first (`_highAsset`), by choice of the concrete test.
///
/// Two modes. Well-funded: every pool of the book holds a full-range position of at least 10%
/// of the swapped pool's, and nothing else odd. Adversarial: pools may be empty or dust, a
/// narrow band may sit on one, and the swapped pool itself may be thin; each such act adds the
/// tag of the accepted class it belongs to (E1 decoy, E2 edge capture).
abstract contract ArbitrageFuzzWorld is MultiWorld {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    /// What one seed makes: the market, the swapped pool, and the swap.
    struct Swap {
        uint256 market;
        address home;
        PoolKey pool;
        bool zeroForOne;
        uint256 amount;
        /// Zero for an ordinary pool of the market, one for a connecting pool or a pool of two
        /// chosen tokens, whose swap opens a book in each token (`searchMany`).
        uint256 kind;
    }

    /// The generator's state: the seed's random stream, the mode, and what it did.
    uint256 internal rng;
    bool internal adversarial;
    /// Realistic worlds keep to what a live chain sustains: pools a little apart, small
    /// trades, SZR's pool above NAV. Stress worlds are the wide generator.
    bool internal realistic;
    bool internal tagE1;
    bool internal tagE2;
    string internal tags;
    bool internal ethChosen;
    PoolKey[] internal hookedPools;
    PoolKey internal extraPartnerPool;

    /// Price offsets (in parts per 10,000 of the square-root price) pools may start at: up to
    /// 3% in stress worlds, up to 0.3% in realistic ones.
    int256[7] internal offsets = [int256(-300), -100, -30, 0, 30, 100, 300];
    int256[7] internal smallOffsets = [int256(-30), -10, -3, 0, 3, 10, 30];
    /// Pool over NAV in realistic worlds: 1 to 10.
    uint256[6] internal highRatios = [uint256(1e18), 1.6e18, 2.5e18, 4e18, 6.3e18, 10e18];
    /// A pool's fee in parts per million: 0.01%, 0.05%, 0.3% and 1%.
    uint24[4] internal fees = [uint24(100), 500, 3_000, 10_000];
    /// Pool over NAV, in WAD: 0.1 to 10 in steps of a fifth of a decade.
    uint256[11] internal ratios = [
        uint256(0.1e18),
        0.16e18,
        0.25e18,
        0.4e18,
        0.63e18,
        1e18,
        1.6e18,
        2.5e18,
        4e18,
        6.3e18,
        10e18
    ];

    /// The liquidity router refunds the ether it was sent beyond what a position took.
    receive() external payable { }

    function _roll(uint256 modulus) internal returns (uint256) {
        rng = uint256(keccak256(abi.encode(rng)));
        return rng % modulus;
    }

    function _tag(string memory what) internal {
        tags = string.concat(tags, what, " ");
        if (keccak256(bytes(what)) == keccak256("E1")) tagE1 = true;
        if (keccak256(bytes(what)) == keccak256("E2")) tagE2 = true;
    }

    /// A pool starts at the square-root price of one, moved by one of the offsets.
    function _startPrice() internal returns (uint160) {
        int256 offset = realistic
            ? smallOffsets[_roll(smallOffsets.length)]
            : offsets[_roll(offsets.length)];
        return uint160(uint256(int256(1 << 96) * (10_000 + offset) / 10_000));
    }

    /// The liquidity a pool of the book is given: at least a tenth of the swapped pool's (the
    /// swapped pool holds 1e24) when well-funded; anything at all when adversarial.
    function _units() internal returns (uint256 units) {
        uint256 pick = _roll(6);
        if (!adversarial) return [uint256(1e23), 3e23, 1e24, 2e24, 5e23, 1e24][pick];
        units = [uint256(0), 1e12, 1e18, 1e22, 1e24, 3e24][pick];
        if (units < 1e23) _tag("E1");
    }

    function _input(PoolKey memory pool, bool zeroForOne) internal pure returns (address) {
        return Currency.unwrap(zeroForOne ? pool.currency0 : pool.currency1);
    }

    /// Spends from the generator's own supply of the input token, never more than a tenth.
    /// A pre-trade is up to 1,000 units in realistic worlds, a swap up to 5,000; stress worlds
    /// go to 20,000.
    function _amount(PoolKey memory pool, bool zeroForOne, bool pre)
        internal
        returns (uint256 amount)
    {
        uint256 held = TestAsset(_input(pool, zeroForOne)).balanceOf(address(this));
        uint256 pick = _roll(7);
        if (realistic) {
            amount = [uint256(1e17), 1e18, 1e19, 1e20, 1e21, pre ? 1e21 : 5e21, 1e21][pick];
        } else {
            amount = [uint256(1e17), 1e18, 1e19, 1e20, 1e21, 5e21, 2e22][pick];
        }
        if (amount > held / 10) amount = held / 10;
    }

    /// Opens a gap the market is off for, with a trade nobody searches around.
    function _preTrade(PoolKey memory pool) internal {
        bool zeroForOne = _roll(2) == 0;
        uint256 amount = _amount(pool, zeroForOne, true);
        if (amount == 0) return;
        _trade(pool, _input(pool, zeroForOne), amount);
    }

    /// Adds a narrow band of liquidity around a pool's price: the shape the decoy uses.
    function _narrowBand(PoolKey memory pool) internal {
        (, int24 tick,,) = manager.getSlot0(pool.toId());
        int24 base = tick / 60 * 60;
        _tag("E1");
        provider.modifyLiquidity(
            pool, IPoolManager.ModifyLiquidityParams(base - 60, base + 60, 2e24, 0), ""
        );
    }

    // ----- SZR's market -----

    /// An extra pool of SZR's market. A pool a key already has, or one the world cannot fund,
    /// is skipped, which is the one place a seed does not fully decide what is built.
    function extraSzrPool(uint256 partnerPick, uint24 fee, uint160 price, uint256 units)
        external
        returns (PoolKey memory pool)
    {
        require(msg.sender == address(this), "self");
        address partner = [address(backing), address(usd), address(0)][partnerPick];
        if (partner == address(0)) {
            // A second partner token, with the pool that connects it to WETH.
            pool = _addPartner(_newAsset());
            extraPartnerPool = pool;
            return pool;
        }
        pool = _register(partner, fee, price);
        if (units != 0) _provide(pool, units);
    }

    function _szrExtraPool(uint256 partnerPick) internal {
        uint24 fee = fees[_roll(fees.length)];
        uint160 price = _startPrice();
        uint256 units = _units();
        try this.extraSzrPool(partnerPick, fee, price, units) returns (PoolKey memory pool) {
            hookedPools.push(pool);
        } catch { }
    }

    function _szrWorld() internal returns (Swap memory swap) {
        _poolAtNavRatio(realistic ? highRatios[_roll(6)] : ratios[_roll(ratios.length)]);
        poolUnits = 1e24;
        hookedPools.push(usdPool);
        uint256 extras = _roll(4);
        for (uint256 index; index < extras; index++) {
            if (szr.balanceOf(address(this)) < 4e24) break;
            _szrExtraPool(_roll(3));
        }
        _szrAdversity();
        _szrGaps();
        PoolKey memory pool = hookedPools[_roll(hookedPools.length)];
        swap = _swapIn(pool, 1);
        swap.home = address(szr);
    }

    /// Adversarial worlds also thin the swapped pool, or put a band on a leader.
    function _szrAdversity() internal {
        if (!adversarial) return;
        if (_roll(3) == 0) _narrowBand(hookedPools[_roll(hookedPools.length)]);
        if (_roll(4) == 0) {
            _tag("E2");
            PoolKey memory pool = hookedPools[_roll(hookedPools.length)];
            provider.modifyLiquidity(
                pool,
                IPoolManager.ModifyLiquidityParams(
                    TickMath.minUsableTick(60), TickMath.maxUsableTick(60), -int256(9e23), 0
                ),
                ""
            );
        }
    }

    /// With the market off, trades open gaps; then it is switched on again.
    function _szrGaps() internal {
        uint32 allowance = hook.market(1).gasLimit;
        uint128 profit = hook.minimumProfit(1, address(szr));
        uint64 edge = hook.market(1).minimumEdge;
        hook.setLimits(1, address(szr), 0, profit, edge);
        uint256 trades = _roll(3);
        for (uint256 index; index < trades; index++) {
            uint256 pick = _roll(hookedPools.length + 1);
            _preTrade(pick == hookedPools.length ? mainPool : hookedPools[pick]);
        }
        hook.setLimits(1, address(szr), allowance, profit, edge);
    }

    function _swapIn(PoolKey memory pool, uint256 market) internal returns (Swap memory swap) {
        swap.market = market;
        swap.pool = pool;
        swap.zeroForOne = _roll(2) == 0;
        swap.amount = _amount(pool, swap.zeroForOne, false);
    }

    // ----- an outside market -----

    function extraOutsidePool(
        address one,
        address other,
        uint24 fee,
        uint160 price,
        uint256 units
    ) external returns (PoolKey memory pool) {
        require(msg.sender == address(this), "self");
        pool = _pair(one, other, fee, address(hook));
        vm.prank(team);
        hook.createPool(id, pool, price);
        if (units != 0) _provide(pool, units);
    }

    /// Leaders of a group are its existing ones and the new pool, at most three.
    function _join(address base, address partner, PoolKey memory pool) internal {
        bytes32[] memory current = hook.leadersOf(id, base, partner);
        if (current.length >= 3) return;
        bytes32[] memory list = new bytes32[](current.length + 1);
        for (uint256 index; index < current.length; index++) {
            list[index] = current[index];
        }
        list[current.length] = _id(pool);
        _lead(base, partner, list);
    }

    function _outsideWorld() internal returns (Swap memory swap) {
        uint256 extras = _roll(4);
        PoolKey[] memory made = new PoolKey[](extras);
        uint256 count;
        for (uint256 index; index < extras; index++) {
            address partner = _roll(2) == 0 ? address(coin) : address(dai);
            uint24 fee = fees[_roll(fees.length)];
            uint160 price = _startPrice();
            uint256 units = _units();
            try this.extraOutsidePool(address(backing), partner, fee, price, units) returns (
                PoolKey memory pool
            ) {
                made[count++] = pool;
                _join(address(backing), partner, pool);
            } catch { }
        }
        assembly ("memory-safe") {
            mstore(made, count)
        }
        extras = count;
        if (_roll(2) == 0) _outsideMoreTokens();
        _outsideAdversity();
        _outsideGaps(made);
        PoolKey memory pool = _roll(3) == 0 ? second : first;
        if (extras != 0) {
            if (_roll(2) == 0) pool = made[_roll(extras)];
        }
        address home = address(backing);
        uint256 kind;
        // Half the swaps are in a connecting pool or a pool of two chosen tokens.
        if (_roll(2) == 0) (pool, home, kind) = _bookOpeningPool();
        swap = _swapIn(pool, id);
        swap.home = home;
        swap.kind = kind;
    }

    /// A pool that opens a book in each of two tokens when it is swapped: the market's
    /// connecting pool of coin and dai, or a pool of two chosen tokens. Its profit is valued
    /// in the first chosen token it holds, or at parity when it holds none.
    function _bookOpeningPool()
        internal
        returns (PoolKey memory pool, address home, uint256 kind)
    {
        uint256 pick = _roll(4);
        kind = 1;
        if (pick == 0) return (stable, address(backing), kind);
        if (pick == 1) return (usdCoin, address(usd), kind);
        if (pick == 2) return (usdDai, address(usd), kind);
        return (wethDai, address(backing), kind);
    }

    /// A third chosen token, native ETH, with a pool and a group of its own.
    function _outsideMoreTokens() internal {
        vm.etch(address(backing), address(new WrappingAsset()).code);
        vm.deal(address(this), 1e30);
        vm.deal(address(backing), 1e27);
        hook.setProfitToken(address(0), desk);
        address[] memory tokens = new address[](3);
        tokens[0] = address(backing);
        tokens[1] = address(usd);
        tokens[2] = address(0);
        vm.prank(team);
        hook.setMinimumProfit(id, address(0), 1e15);
        vm.prank(team);
        hook.setTokens(id, tokens);
        PoolKey memory eth = _pair(address(0), address(coin), 3_000, address(hook));
        vm.prank(team);
        hook.createPool(id, eth, uint160(1 << 96));
        provider.modifyLiquidity{ value: 2e24 }(
            eth,
            IPoolManager.ModifyLiquidityParams(
                TickMath.minUsableTick(60), TickMath.maxUsableTick(60), 1e24, 0
            ),
            ""
        );
        _lead(address(0), address(coin), _list(_id(eth)));
        ethChosen = true;
    }

    function _outsideAdversity() internal {
        if (!adversarial) return;
        if (_roll(3) == 0) _narrowBand(_roll(2) == 0 ? first : second);
        if (_roll(4) == 0) {
            _tag("E2");
            provider.modifyLiquidity(
                first,
                IPoolManager.ModifyLiquidityParams(
                    TickMath.minUsableTick(60), TickMath.maxUsableTick(60), -int256(9e23), 0
                ),
                ""
            );
        }
    }

    function _outsideGaps(PoolKey[] memory made) internal {
        vm.prank(team);
        hook.setLimits(id, address(backing), 0, 1e15, 1.0001e18);
        uint256 trades = _roll(3);
        for (uint256 index; index < trades; index++) {
            uint256 pick = _roll(made.length + 2);
            _preTrade(pick >= made.length ? (pick == made.length ? first : second) : made[pick]);
        }
        _limits(address(backing), 1e15);
    }

    // ----- the world of a seed -----

    /// A world and its swap, from `seed` alone. SZR's market half the time, an outside market
    /// the rest.
    function _generate(uint256 seed, bool adversarial_, bool realistic_)
        internal
        returns (Swap memory swap)
    {
        rng = uint256(keccak256(abi.encode("world", seed)));
        adversarial = adversarial_;
        realistic = realistic_;
        tagE1 = false;
        tagE2 = false;
        tags = "";
        ethChosen = false;
        delete hookedPools;
        swap = _roll(2) == 0 ? _szrWorld() : _outsideWorld();
    }
}
