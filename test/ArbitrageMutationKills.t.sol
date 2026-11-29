// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ArbitrageWorld } from "./utils/ArbitrageWorld.sol";
import { ArbitrageApi } from "../src/arbitrage/ArbitrageApi.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { TransientStateLibrary } from "v4-core/libraries/TransientStateLibrary.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { TickMath } from "v4-core/libraries/TickMath.sol";
import { PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { TopUpRouter } from "./utils/Routers.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { ArbitrageLogic } from "../src/arbitrage/ArbitrageLogic.sol";
import { Vm } from "forge-std/Vm.sol";

/// @dev Marks a token as synced with the pool manager, then calls `arb`, in one call.
contract SyncThenArb {
    IPoolManager internal immutable manager;

    constructor(IPoolManager poolManager) {
        manager = poolManager;
    }

    function run(ArbitrageApi hook, address token, bytes32 poolId) external returns (uint256) {
        manager.sync(Currency.wrap(token));
        return hook.arb(poolId);
    }
}

/// @dev Does everything of one scenario in a single unlock: takes all SZR, swaps the USD pool
/// (whose search after the swap is then undone by `Drained`), repays, moves the hookless main
/// pool past the USD pool, and then either swaps the USD pool once more or lets `arb` run
/// after the unlock, in the same call. Every delta is settled at the end.
contract RememberRouter is IUnlockCallback {
    using TransientStateLibrary for IPoolManager;
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    IPoolManager internal immutable manager;
    address internal payer;
    address internal immutable szr;
    address[3] internal tokens;
    PoolKey internal usdPool;
    PoolKey internal mainPool;
    address internal usd;
    address internal weth;
    bool internal viaArb;

    constructor(IPoolManager poolManager, address szr_) {
        manager = poolManager;
        szr = szr_;
    }

    function run(
        ArbitrageApi hook,
        PoolKey memory usdPool_,
        PoolKey memory mainPool_,
        address usd_,
        address weth_,
        bool viaArb_,
        bytes32 arbPool
    ) external {
        payer = msg.sender;
        usdPool = usdPool_;
        mainPool = mainPool_;
        usd = usd_;
        weth = weth_;
        viaArb = viaArb_;
        tokens = [szr, usd_, weth_];
        manager.unlock("");
        if (viaArb_) hook.arb(arbPool);
    }

    function _swap(PoolKey memory pool, address input, uint256 amount, uint160 limit) internal {
        bool zeroForOne = Currency.unwrap(pool.currency0) == input;
        if (limit == 0) {
            limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        }
        manager.swap(pool, IPoolManager.SwapParams(zeroForOne, -int256(amount), limit), "");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        require(msg.sender == address(manager));
        uint256 held = TestAsset(szr).balanceOf(address(manager));
        manager.take(Currency.wrap(szr), address(this), held);
        _swap(usdPool, usd, 50_000e18, 0);
        manager.sync(Currency.wrap(szr));
        TestAsset(szr).transfer(address(manager), held);
        manager.settle();
        (uint160 root,,,) = manager.getSlot0(usdPool.toId());
        // The USD pool's price of SZR, as a square root, then 1.5% above it for the main pool.
        uint256 usdSide = Currency.unwrap(usdPool.currency0) == szr
            ? uint256(root)
            : (1 << 192) / uint256(root);
        uint256 target = usdSide * 10_149 / 10_000;
        bool szrFirst = Currency.unwrap(mainPool.currency0) == szr;
        _swap(mainPool, weth, 1e30, uint160(szrFirst ? target : (1 << 192) / target));
        if (!viaArb) _swap(usdPool, usd, 1e18, 0);
        for (uint256 index; index < 3; index++) {
            Currency currency = Currency.wrap(tokens[index]);
            int256 delta = manager.currencyDelta(address(this), currency);
            if (delta < 0) {
                manager.sync(currency);
                TestAsset(tokens[index]).transferFrom(payer, address(manager), uint256(-delta));
                manager.settle();
            } else if (delta > 0) {
                manager.take(currency, payer, uint256(delta));
            }
        }
        return "";
    }
}

/// @dev Mutation kills (docs/specs/hook-mutation-kills.md, Group 1).
contract ArbitrageMutationKillsTest is ArbitrageWorld {
    /// N08 and L28: a token marked as synced with nothing paid in is only a mark. `arb` must
    /// clear it and earn, not revert `Busy`, which is for a caller who paid in first.
    function testArbWithAnEmptySyncMarkIsNotBusy() public {
        _untrack(usdPool);
        backing.approve(address(core), type(uint256).max);
        core.donateBacking(40_000_000e18);
        SyncThenArb router = new SyncThenArb(manager);
        assertGt(router.run(hook, address(backing), _id(mainPool)), 0, "arb earns");
    }

    function _scenario(bool viaArb)
        internal
        returns (uint256 undone, uint256 arbitraged, uint256 failed)
    {
        RememberRouter router = new RememberRouter(manager, address(szr));
        szr.approve(address(router), type(uint256).max);
        usd.approve(address(router), type(uint256).max);
        backing.approve(address(router), type(uint256).max);
        vm.recordLogs();
        router.run(
            hook, usdPool, mainPool, address(usd), address(backing), viaArb, _id(usdPool)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 index; index < logs.length; index++) {
            bytes32 topic = logs[index].topics[0];
            if (topic == ArbitrageLogic.SearchUndone.selector) undone++;
            if (topic == ArbitrageLogic.Arbitraged.selector) arbitraged++;
            if (topic == ArbitrageLogic.CycleFailed.selector) failed++;
        }
    }

    /// P02: the search before a swap forgets what an earlier swap's search remembered. The
    /// first swap's search after it is undone, leaving its book remembered; the main pool then
    /// moves, and the second swap must price afresh and trade, not plan on stale prices.
    function testASwapAfterAnUndoneSearchPricesAfresh() public {
        (uint256 undone, uint256 arbitraged, uint256 failed) = _scenario(false);
        assertGt(undone, 0, "the first swap's search is undone");
        assertGt(arbitraged, 0, "the second swap trades");
        assertEq(failed, 0, "no cycle fails on stale prices");
    }

    /// P03: `arb` reads every price, not the book an earlier swap left remembered.
    function testArbAfterAnUndoneSearchPricesAfresh() public {
        (uint256 undone, uint256 arbitraged,) = _scenario(true);
        assertGt(undone, 0, "the swap's search is undone");
        assertGt(arbitraged, 0, "arb earns");
    }

    /// L15: a router that pays in two parts has its first part credited before the search. If
    /// the only cycle the search tries fails, and so earns nothing, the token is still marked
    /// again, so the second part is counted and the swap settles.
    function testTopUpRouterSettlesWhenTheOnlyCycleFails() public {
        _fakeVenue(21_960, 1e22);
        TopUpRouter router = new TopUpRouter(manager);
        szr.approve(address(router), type(uint256).max);
        vm.recordLogs();
        uint256 paid = szr.balanceOf(address(this));
        assertGt(router.trade(usdPool, address(szr), 1_000e18), 0, "swap filled");
        assertGt(_failures(), 0, "the cycle failed");
        assertEq(paid - szr.balanceOf(address(this)), 1_000e18, "router paid exactly once");
        _assertHookEmpty();
    }
}
