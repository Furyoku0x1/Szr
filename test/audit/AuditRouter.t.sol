// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { Vm } from "forge-std/Vm.sol";
import { registerTestVenues } from "../utils/TestVenueAdapter.sol";
import { IndexPools } from "../../src/index/pools/IndexPools.sol";
import { IndexPoolsRouterBase } from "../IndexPoolsRouter.t.sol";
import { ReentrantHook } from "../IndexPoolsRouterGaps.t.sol";

/// A venue (a contract, as registration requires) that accepts the router's ETH.
contract AuditEthVenue {
    receive() external payable { }
}

/// Audit 2026-12-14, router against the current singleton. A fuzz over random routes
/// (1 to 3 steps over seven pools, chained or not, exact-in and exact-out, a share pool,
/// ETH or any token at either end, wrong `msg.value`), with dust left on the router by
/// others. After every call, successful or reverted, the router keeps exactly its dust, no
/// ETH and no allowance (R1, R3); on success every party's balance change matches the net
/// of the singleton's own `Swapped` events.
contract AuditRouterTest is IndexPoolsRouterBase {
    bytes32 internal constant SWAPPED =
        keccak256("Swapped(uint256,address,address,address,uint256,uint256,uint256)");
    uint256 internal constant DUST = 7e12;

    address internal shareAB;
    uint256[] internal pids;
    address[] internal firstOf;
    address[] internal secondOf;
    address[] internal ends;

    IndexPools.Step[] internal route;
    address internal fIn;
    address internal fOut;
    uint256 internal fMaxIn;
    uint256 internal fMinOut;
    uint256 internal fValue;
    uint256 internal lastIn;
    uint256 internal lastOut;
    int256[] internal net;

    function setUp() public override {
        super.setUp();
        shareAB = pools.pool(idAB).share;
        uint256 idShareWeth = _createSharePool(shareAB, address(weth), 1e22, 1000 ether);
        _addPool(idWethA, address(weth), address(tokenA));
        _addPool(idAB, address(tokenA), address(tokenB));
        _addPool(idBC, address(tokenB), address(tokenC));
        _addPool(idCD, address(tokenC), address(tokenD));
        _addPool(idAB2, address(tokenA), address(tokenB));
        _addPool(idBWeth, address(tokenB), address(weth));
        _addPool(idShareWeth, shareAB, address(weth));
        trackedTokens.push(shareAB);
        ends.push(address(0));
        for (uint256 i; i < trackedTokens.length; i++) {
            ends.push(trackedTokens[i]);
        }
        vm.deal(trader, 1000 ether);
        // Leftovers of earlier users: nobody may sweep or spend them.
        tokenA.mint(address(router), DUST);
        tokenB.mint(address(router), DUST);
        tokenC.mint(address(router), 7);
        tokenD.mint(address(router), DUST);
        _mintOrWrap(address(weth), address(router), DUST);
        vm.deal(address(router), DUST);
        _snapshotBaseline();
    }

    function _addPool(uint256 id, address first, address second) internal {
        pids.push(id);
        firstOf.push(first);
        secondOf.push(second);
    }

    function testFuzz_anyRouteLeavesRouterEmptyAndMatchesSingleton(uint256 seed) public {
        _buildRoute(seed);
        _pickEnds(seed);
        int256[] memory traderBefore = _balances(trader);
        int256[] memory recipBefore = _balances(recipient);
        vm.recordLogs();
        bool ok = _callRouter();
        _assertR1R3();
        if (!ok) {
            _assertSame(_balances(trader), traderBefore);
            _assertSame(_balances(recipient), recipBefore);
            return;
        }
        _netFromLogs(vm.getRecordedLogs());
        _checkAccounting(traderBefore, recipBefore);
    }

    /// A hook on a route pool, called while the router holds the caller's input and an
    /// allowance to the singleton, starts its own nested singleton swap: the singleton pulls
    /// from the hook, never from the router, so the attack fails and the router stays empty.
    function test_hookCannotSpendRouterAllowanceMidSwap() public {
        ReentrantHook hook = new ReentrantHook();
        uint256 idHooked =
            _createPairPool(address(tokenA), address(tokenB), 1000, address(hook), 1_000_000);
        IndexPools.Step[] memory theft =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 5e18, true, 0));
        hook.arm(address(pools), abi.encodeCall(IndexPools.swap, (theft, address(hook), FAR)));

        IndexPools.Step[] memory steps =
            _steps1(_step(idHooked, address(tokenA), address(tokenB), 1e18, true, 0));
        uint256 traderBefore = tokenA.balanceOf(trader);
        vm.prank(trader);
        (uint256 spent,) =
            router.swap(steps, address(tokenA), 10e18, address(tokenB), 0, recipient, FAR);

        assertTrue(hook.beforeReentered());
        assertFalse(hook.beforeOk());
        assertFalse(hook.afterOk());
        // The pull aimed at the hook (which holds nothing), not a reentrancy refusal.
        bytes memory pullFailed =
            abi.encodeWithSelector(SafeTransferLib.TransferFromFailed.selector);
        assertEq(hook.beforeResult(), pullFailed);
        assertEq(hook.afterResult(), pullFailed);
        assertEq(tokenB.balanceOf(address(hook)), 0);
        assertEq(spent, 1e18);
        assertEq(traderBefore - tokenA.balanceOf(trader), 1e18);
        _assertR1R3();
    }

    /// Finding (Low): fees earned by in-flight shares stay on the router. With ETH out, the
    /// singleton pays a surplus share to the router, and route hooks run (`afterSwap`) before
    /// the router forwards it. A hook trading in the share's own pool raises its fees per
    /// share, so the router earns fees on shares it holds for a moment. Forwarding to a
    /// venue moves no fees (custodial rule), so the claim stays with the router, and the next
    /// caller whose ETH-out route forwards the same share takes it.
    function testFinding_inFlightShareFeesStrandedOnRouter() public {
        address venue = address(new AuditEthVenue());
        address[] memory venues = new address[](1);
        venues[0] = venue;
        registerTestVenues(address(pools), venues);
        (ReentrantHook hook, uint256 idHookC) = _armedShareHook();
        uint256 idShareWeth = pids[6];

        IndexPools.Step[] memory steps = _steps2(
            _step(idHookC, address(tokenC), shareAB, 2e20, false, FAR),
            _step(idShareWeth, shareAB, address(weth), 1 ether, false, FAR)
        );
        vm.prank(trader);
        router.swap(steps, address(tokenC), 100e6, address(0), 1 ether, venue, FAR);
        assertTrue(hook.afterOk());
        _assertR1R3();
        uint256 stranded = _routerEarnedA();
        assertGt(stranded, 0, "router keeps a fee claim");
        emit log_named_uint("stranded tokenA wei", stranded);
        assertEq(pools.deferred(address(router), address(tokenA)), 0);

        // A later, hookless ETH-out call forwarding the same share hands it to its recipient.
        hook.arm(address(0), "");
        address other = makeAddr("other");
        vm.prank(trader);
        router.swap(steps, address(tokenC), 100e6, address(0), 1 ether, other, FAR);
        assertEq(_routerEarnedA(), 0);
        assertGe(_earnedA(other), stranded);
    }

    /// A hooked (shareAB, tokenC) pool whose hook swaps tokenA into pool `idAB` itself.
    function _armedShareHook() internal returns (ReentrantHook hook, uint256 id) {
        hook = new ReentrantHook();
        address[] memory list = _pairSorted(shareAB, address(tokenC));
        id = _create(list, _equal(2), FEE, address(hook), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[list[0] == shareAB ? 0 : 1] = 1e22;
        amounts[list[0] == shareAB ? 1 : 0] = 1000e6;
        tokenC.mint(address(this), 1000e6);
        tokenC.approve(address(pools), type(uint256).max);
        pools.start(id, amounts, 1e24, FAR);
        tokenA.mint(address(hook), 100e18);
        vm.prank(address(hook));
        tokenA.approve(address(pools), type(uint256).max);
        IndexPools.Step[] memory trade =
            _steps1(_step(idAB, address(tokenA), address(tokenB), 10e18, true, 0));
        hook.arm(address(pools), abi.encodeCall(IndexPools.swap, (trade, address(hook), FAR)));
    }

    function _routerEarnedA() internal view returns (uint256) {
        return _earnedA(address(router));
    }

    function _earnedA(address holder) internal view returns (uint256) {
        address[] memory list = pools.tokens(idAB);
        uint256[] memory amounts = pools.earned(idAB, holder);
        return list[0] == address(tokenA) ? amounts[0] : amounts[1];
    }

    function _r(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _one(address token) internal view returns (uint256) {
        if (token == address(0)) return 1 ether;
        return 10 ** ERC20(token).decimals();
    }

    function _buildRoute(uint256 seed) internal {
        delete route;
        uint256 count = _r(seed, 0) % 3 + 1;
        for (uint256 i; i < count; i++) {
            uint256 k = _r(seed, 10 + i) % pids.length;
            bool flip = _r(seed, 20 + i) % 2 == 1;
            if (i > 0) {
                if (_r(seed, 60 + i) % 3 != 0) {
                    (k, flip) = _connected(route[i - 1].tokenOut, _r(seed, 70 + i));
                }
            }
            address tIn = flip ? secondOf[k] : firstOf[k];
            address tOut = flip ? firstOf[k] : secondOf[k];
            bool exactIn = _r(seed, 30 + i) % 3 != 0;
            uint256 one = _one(exactIn ? tIn : tOut);
            uint256 amount = one / 1000 + _r(seed, 40 + i) % (30 * one);
            if (i > 0) {
                if (exactIn) {
                    if (route[i - 1].tokenOut == tIn) {
                        if (_r(seed, 80 + i) % 2 == 0) amount = pools.CHAIN();
                    }
                }
            }
            uint256 limit = exactIn ? 0 : FAR;
            route.push(IndexPools.Step(pids[k], tIn, tOut, amount, exactIn, limit));
        }
    }

    /// A pool holding `token`, searched from a random start, entered on `token`'s side.
    function _connected(address token, uint256 rand)
        internal
        view
        returns (uint256 k, bool flip)
    {
        uint256 n = pids.length;
        for (uint256 j; j < n; j++) {
            k = (rand + j) % n;
            if (firstOf[k] == token) return (k, false);
            if (secondOf[k] == token) return (k, true);
        }
        return (rand % n, false);
    }

    function _pickEnds(uint256 seed) internal {
        fIn = route[0].tokenIn;
        fOut = route[route.length - 1].tokenOut;
        if (_r(seed, 50) % 4 == 0) fIn = ends[_r(seed, 51) % ends.length];
        if (_r(seed, 52) % 4 == 0) fOut = ends[_r(seed, 53) % ends.length];
        if (fIn == address(weth)) {
            if (_r(seed, 54) % 2 == 0) fIn = address(0);
        }
        if (fOut == address(weth)) {
            if (_r(seed, 55) % 2 == 0) fOut = address(0);
        }
        uint256 one = _one(fIn);
        fMaxIn = 150 * one;
        if (_r(seed, 56) % 4 == 0) fMaxIn = _r(seed, 57) % (150 * one) + 1;
        fMinOut = 0;
        if (_r(seed, 58) % 5 == 0) fMinOut = _r(seed, 59) % (40 * _one(fOut));
        fValue = fIn == address(0) ? fMaxIn : 0;
        uint256 valueMode = _r(seed, 90) % 10;
        if (valueMode == 0) fValue += 1;
        if (valueMode == 1) fValue = fIn == address(0) ? 0 : 1;
    }

    function _callRouter() internal returns (bool) {
        vm.prank(trader);
        try router.swap{ value: fValue }(
            route, fIn, fMaxIn, fOut, fMinOut, recipient, FAR
        ) returns (
            uint256 amountIn, uint256 amountOut
        ) {
            lastIn = amountIn;
            lastOut = amountOut;
            return true;
        } catch {
            return false;
        }
    }

    /// Tracked token balances of `who`, then its ETH last.
    function _balances(address who) internal view returns (int256[] memory b) {
        uint256 n = trackedTokens.length;
        b = new int256[](n + 1);
        for (uint256 i; i < n; i++) {
            b[i] = int256(ERC20(trackedTokens[i]).balanceOf(who));
        }
        b[n] = int256(who.balance);
    }

    function _assertSame(int256[] memory a, int256[] memory b) internal pure {
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i], b[i], "balance moved");
        }
    }

    function _indexOf(address token) internal view returns (uint256) {
        for (uint256 i; i < trackedTokens.length; i++) {
            if (trackedTokens[i] == token) return i;
        }
        revert("untracked");
    }

    /// Net paid into the singleton per tracked token (negative: paid out by it).
    function _netFromLogs(Vm.Log[] memory logs) internal {
        delete net;
        for (uint256 i; i < trackedTokens.length; i++) {
            net.push(0);
        }
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(pools)) continue;
            if (logs[i].topics[0] != SWAPPED) continue;
            address tIn = address(uint160(uint256(logs[i].topics[2])));
            address tOut = address(uint160(uint256(logs[i].topics[3])));
            (address sender, uint256 amountIn, uint256 amountOut,) =
                abi.decode(logs[i].data, (address, uint256, uint256, uint256));
            assertEq(sender, address(router));
            net[_indexOf(tIn)] += int256(amountIn);
            net[_indexOf(tOut)] -= int256(amountOut);
        }
    }

    /// Every token the singleton paid out reaches the recipient, except surplus input when
    /// ETH goes out (refunded to the trader); the trader pays exactly the net input.
    function _checkAccounting(int256[] memory traderBefore, int256[] memory recipBefore)
        internal
        view
    {
        uint256 n = trackedTokens.length;
        int256[] memory expTrader = new int256[](n + 1);
        int256[] memory expRecip = new int256[](n + 1);
        address resolvedIn = fIn == address(0) ? address(weth) : fIn;
        address resolvedOut = fOut == address(0) ? address(weth) : fOut;
        for (uint256 i; i < n; i++) {
            int256 delta = net[i];
            if (trackedTokens[i] == resolvedIn) {
                bool toTrader = delta > 0;
                if (fOut == address(0)) toTrader = true;
                if (toTrader) expTrader[fIn == address(0) ? n : i] = -delta;
                if (!toTrader) expRecip[i] = -delta;
                assertEq(lastIn, delta > 0 ? uint256(delta) : 0, "amountIn");
                continue;
            }
            assertLe(delta, 0, "pulled a token the caller never gave");
            bool ethOut = trackedTokens[i] == resolvedOut;
            if (fOut != address(0)) ethOut = false;
            expRecip[ethOut ? n : i] = -delta;
            if (trackedTokens[i] == resolvedOut) assertEq(lastOut, uint256(-delta), "out");
        }
        assertGe(lastOut, fMinOut, "R2");
        assertLe(lastIn, fMaxIn, "R2");
        int256[] memory traderNow = _balances(trader);
        int256[] memory recipNow = _balances(recipient);
        for (uint256 i; i <= n; i++) {
            assertEq(traderNow[i] - traderBefore[i], expTrader[i], "trader delta");
            assertEq(recipNow[i] - recipBefore[i], expRecip[i], "recipient delta");
        }
    }
}
