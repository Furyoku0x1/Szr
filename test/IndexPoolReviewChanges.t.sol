// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IIndexHook } from "../src/interfaces/IIndexHook.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken, IndexWorld, MockIndexHook } from "./utils/IndexWorld.sol";

/// An open hook that, for one chosen sender, first takes the token out down to exactly the
/// outflow floor, so that sender's swap fails. Its own trade is undone with the failed swap.
contract CensorHook is IIndexHook {
    IndexPool public pool;
    address public target;

    function setUp(IndexPool pool_, address target_) external {
        pool = pool_;
        target = target_;
        address[] memory list = pool_.tokens();
        for (uint256 index; index < list.length; index++) {
            ERC20(list[index]).approve(address(pool_), type(uint256).max);
        }
    }

    function beforeSwap(address sender, address tokenIn, address tokenOut) external {
        if (sender != target) return;
        address[] memory list = pool.tokens();
        uint256 out = tokenOut == list[0] ? 0 : 1;
        uint256 balance = pool.balances()[out];
        uint256 floor = FixedPointMathLib.divUp(balance * 70, 100);
        pool.swap(
            tokenIn,
            tokenOut,
            balance - floor,
            false,
            type(uint256).max,
            address(this),
            type(uint256).max
        );
    }

    function afterSwap(address, address, address, uint256, uint256) external { }
}

/// @dev `docs/specs/index-pool-math-tests.md`, "Changes after the review": `claim` to a
/// recipient, `totalSupply` refused mid-operation, and the open-hook censorship it records.
contract IndexPoolReviewChangesTest is IndexWorld {
    address internal holder = makeAddr("holder");
    address internal other = makeAddr("other");
    address internal stranger = makeAddr("stranger");

    function _deferred() internal returns (IndexPool pool, address token, uint256 amount) {
        pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        token = pool.tokens()[0];
        pool.transfer(holder, 1e22);
        // The holder cannot receive this token, as a blocklisted address cannot.
        vm.mockCallRevert(token, abi.encodeWithSelector(ERC20.transfer.selector, holder), "");
        address[] memory deferring = new address[](1);
        deferring[0] = token;
        vm.startPrank(holder);
        vm.expectRevert();
        pool.exit(1e22, _zeros(2), _none(), FAR);
        pool.exit(1e22, _zeros(2), deferring, FAR);
        vm.stopPrank();
        amount = pool.deferred(holder, token);
        assertGt(amount, 0, "deferred");
    }

    function _assertSolventFor(IndexPool pool) internal view {
        address[] memory holders = new address[](3);
        holders[0] = holder;
        holders[1] = stranger;
        holders[2] = address(this);
        _assertSolvent(pool, holders);
    }

    function testABlockedHolderClaimsToAnotherAddress() public {
        (IndexPool pool, address token, uint256 amount) = _deferred();
        vm.prank(holder);
        vm.expectRevert();
        pool.claim(token);
        vm.expectEmit(address(pool));
        emit IndexPool.Claimed(holder, token, other, amount);
        vm.prank(holder);
        assertEq(pool.claim(token, other), amount, "paid");
        assertEq(IndexToken(token).balanceOf(other), amount, "to the recipient");
        assertEq(pool.deferred(holder, token), 0, "cleared");
        vm.prank(holder);
        assertEq(pool.claim(token, other), 0, "a second claim pays nothing");
        _assertSolventFor(pool);
    }

    function testAStrangerCannotMoveSomeoneElsesAmount() public {
        (IndexPool pool, address token, uint256 amount) = _deferred();
        vm.startPrank(stranger);
        assertEq(pool.claim(token, stranger), 0, "nothing to the stranger");
        assertEq(pool.claim(token, other), 0, "nothing anywhere");
        assertEq(pool.claim(token, holder), 0, "not even to the holder");
        assertEq(pool.claim(token), 0, "nothing to the caller");
        vm.stopPrank();
        assertEq(pool.deferred(holder, token), amount, "the holder's amount stays");
        assertEq(IndexToken(token).balanceOf(stranger), 0, "the stranger got none");
        _assertSolventFor(pool);
    }

    function testZeroAndThePoolAreRefusedAsRecipients() public {
        (IndexPool pool, address token, uint256 amount) = _deferred();
        vm.startPrank(holder);
        vm.expectRevert(IndexPool.InvalidRecipient.selector);
        pool.claim(token, address(0));
        vm.expectRevert(IndexPool.InvalidRecipient.selector);
        pool.claim(token, address(pool));
        vm.stopPrank();
        assertEq(pool.deferred(holder, token), amount, "still owed");
    }

    /// Outside an operation the supply reads as before, share transfers are untouched, and a
    /// hook, called with the lock released, can read it.
    function testTotalSupplyReadsOutsideAnOperation() public {
        MockIndexHook hook = new MockIndexHook();
        IndexPool pool = _pool(
            _same(18, 2), _equal(2), 1e6, address(hook), _isAmsterdam() ? 4_000_000 : 500_000
        );
        hook.setPool(pool);
        assertEq(pool.totalSupply(), 1e24, "read");
        pool.transfer(holder, 1e20);
        assertEq(pool.totalSupply(), 1e24, "a transfer changes nothing");
        hook.setMode(MockIndexHook.Mode.Reenter);
        hook.setReenter(abi.encodeCall(pool.totalSupply, ()));
        address[] memory list = pool.tokens();
        _swap(pool, list[0], list[1], 1e18, true);
        assertTrue(hook.reenterOk(), "the hook reads it");
        assertEq(abi.decode(hook.reenterResult(), (uint256)), 1e24, "the settled supply");
    }

    /// While the pool is locked, inside a token's transfer, the supply is refused.
    function testTotalSupplyIsRefusedInsideAnOperation() public {
        IndexPool pool = _pool(_same(18, 2), _equal(2), 1e6, address(0), 0);
        address[] memory list = pool.tokens();
        IndexToken(list[1]).setReenter(address(pool), abi.encodeCall(pool.totalSupply, ()));
        pool.join(1e21, _maxes(2), FAR);
        assertFalse(IndexToken(list[1]).reenterOk(), "refused");
        assertEq(
            bytes4(IndexToken(list[1]).reenterResult()),
            ReentrancyGuard.Reentrancy.selector,
            "by the lock"
        );
        assertEq(pool.totalSupply(), 1e24 + 1e21, "the join went through");
    }

    /// `index-pool.md`, section 3: an open hook makes a chosen sender's swap fail at no cost
    /// to itself, and no funds are lost. Another sender in the same block passes.
    function testAnOpenHookCanRefuseAChosenSender() public {
        CensorHook hook = new CensorHook();
        factory.setOpenHooks(true);
        address[] memory list = _tokens(_same(18, 2));
        IndexPool pool = IndexPool(
            factory.create("Index", "IDX", list, _weights(8e17, 2e17), FEE, address(hook), 2e6)
        );
        assertFalse(pool.hookApproved(), "open, not approved");
        uint256[] memory units = new uint256[](2);
        units[0] = 1e6;
        units[1] = 1e6;
        _start(pool, units, 1e24);
        address victim = makeAddr("victim");
        _fundAll(victim, pool, 1e40);
        _fundAll(other, pool, 1e40);
        _fundAll(address(hook), pool, 1e40);
        hook.setUp(pool, victim);
        uint256[2] memory held =
            [_balanceOf(list[0], address(hook)), _balanceOf(list[1], address(hook))];
        vm.prank(victim);
        vm.expectRevert(IndexPool.OutflowLimit.selector);
        pool.swap(list[0], list[1], 1e18, true, 0, victim, FAR);
        assertEq(_balanceOf(list[0], address(hook)), held[0], "the hook paid nothing");
        assertEq(_balanceOf(list[1], address(hook)), held[1], "the hook took nothing");
        vm.prank(other);
        pool.swap(list[0], list[1], 1e18, true, 0, other, FAR);
    }
}
