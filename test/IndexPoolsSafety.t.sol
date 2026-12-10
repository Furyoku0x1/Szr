// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsAux } from "../src/index/pools/IndexPoolsAux.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { KitLog, KitToken, IndexPoolsSwapsKit } from "./utils/IndexPoolsSwapsKit.sol";

/// @notice Spec "Safety": a token that calls back into the contract at every point it can,
/// against every entry point and every guarded view.
contract IndexPoolsSafetyTest is IndexPoolsSwapsKit {
    enum Op {
        Join,
        Exit,
        Swap,
        Donate,
        Collect,
        Claim,
        PayProtocol
    }

    struct Attack {
        address target;
        bytes data;
        bool refused;
        string name;
    }

    bytes4 internal constant REENTRANCY = 0xab143c06;

    address[] internal list;
    uint256 internal id;
    uint256 internal spare;
    IndexShare internal share;
    Attack[] internal attacks;

    function setUp() public override {
        super.setUp();
        list = _tokens(_same(18, 2));
        id = _poolWithTokens(list, _equal(2), _units(100_000, 100_000), FEE);
        spare = _create(list, _equal(2), FEE, address(0), 0);
        share = _share(id);
        // The token has shares of its own to send, so a share transfer from it is a real one.
        share.transfer(list[0], 1e20);
        _buildEntryAttacks();
        _buildViewAttacks();
    }

    function _add(address target, bytes memory data, bool refused, string memory name)
        internal
    {
        attacks.push(Attack(target, data, refused, name));
    }

    function _buildEntryAttacks() internal {
        address pool = address(pools);
        IndexPools.Step[] memory steps = _one(_step(id, list[1], list[0], 1e18, true));
        uint256[] memory raw = _flat(2, 1e24);
        address[] memory one = new address[](1);
        one[0] = list[0];
        _add(pool, abi.encodeCall(IndexPoolsAux.start, (spare, raw, 1e24, FAR)), true, "start");
        _add(pool, abi.encodeCall(IndexPoolsAux.join, (id, 1e18, _maxes(2), FAR)), true, "join");
        bytes memory exitData =
            abi.encodeCall(IndexPoolsAux.exit, (id, 1e18, _zeros(2), one, FAR));
        _add(pool, exitData, true, "exit");
        _add(pool, abi.encodeCall(IndexPools.swap, (steps, bob, FAR)), true, "swap");
        _add(pool, abi.encodeCall(IndexPoolsAux.donate, (id, list[0], 1e18)), true, "donate");
        _add(pool, abi.encodeCall(IndexPoolsAux.collect, (id, one)), true, "collect");
        _add(pool, abi.encodeWithSignature("claim(address)", list[0]), true, "claim");
        _add(
            pool,
            abi.encodeWithSignature("claim(address,address)", list[0], bob),
            true,
            "claim2"
        );
        _add(pool, abi.encodeCall(IndexPoolsAux.payProtocol, (list[0])), true, "payProtocol");
        _add(pool, abi.encodeCall(IndexPools.shareMoved, (bob, 1, alice, 1, 1)), true, "moved");
        _add(address(share), abi.encodeCall(share.transfer, (bob, 1)), true, "share.transfer");
        _add(address(share), abi.encodeCall(share.transferFrom, (bob, alice, 1)), true, "from");
    }

    function _buildViewAttacks() internal {
        address pool = address(pools);
        _add(pool, abi.encodeCall(IndexPools.totalSupply, (id)), true, "totalSupply");
        _add(pool, abi.encodeCall(IndexPoolsAux.balances, (id)), true, "balances");
        _add(pool, abi.encodeCall(IndexPoolsAux.previewJoin, (id, 1e18)), true, "previewJoin");
        _add(pool, abi.encodeCall(IndexPoolsAux.previewExit, (id, 1e18)), true, "previewExit");
        _add(pool, abi.encodeCall(IndexPoolsAux.unreleased, (id, list[0])), true, "unreleased");
        _add(pool, abi.encodeCall(IndexPoolsAux.earned, (id, bob)), true, "earned");
        _add(
            pool,
            abi.encodeCall(IndexPoolsAux.feesPerShare, (id, list[0])),
            true,
            "feesPerShare"
        );
        bytes memory quote =
            abi.encodeCall(IndexPools.quoteSwap, (id, list[0], list[1], 1e18, true));
        _add(pool, quote, true, "quoteSwap");
        _add(address(share), abi.encodeCall(share.totalSupply, ()), true, "share.totalSupply");
        _add(pool, abi.encodeCall(IndexPoolsAux.pool, (id)), true, "pool");
        // Reads that hold nothing in flight stay open, and are harmless.
        _add(pool, abi.encodeCall(IndexPoolsAux.tokens, (id)), false, "tokens");
        _add(pool, abi.encodeCall(IndexPoolsAux.weights, (id)), false, "weights");
        _add(pool, abi.encodeWithSignature("poolCount()"), false, "poolCount");
        _add(address(share), abi.encodeCall(share.balanceOf, (bob)), false, "share.balanceOf");
    }

    // ---------------------------------------------------------------- the matrix

    function _prepare(Op op, address token) internal {
        bool earns = op == Op.Collect;
        if (op == Op.PayProtocol) earns = true;
        if (earns) _swapSingle(id, list[0], list[1], 1000e18, true);
        if (op == Op.Claim) {
            address[] memory one = new address[](1);
            one[0] = token;
            pools.exit(id, 1e18, _zeros(2), one, FAR);
        }
    }

    function _exec(Op op) internal {
        address[] memory one = new address[](1);
        one[0] = list[0];
        if (op == Op.Join) pools.join(id, 1e18, _maxes(2), FAR);
        if (op == Op.Exit) pools.exit(id, 1e18, _zeros(2), _none(), FAR);
        if (op == Op.Swap) _swapSingle(id, list[0], list[1], 1000e18, true);
        if (op == Op.Donate) pools.donate(id, list[0], 1e18);
        if (op == Op.Collect) pools.collect(id, one);
        if (op == Op.Claim) pools.claim(list[0]);
        if (op == Op.PayProtocol) pools.payProtocol(list[0]);
    }

    /// Runs `op` with the token calling `attack` at its first transfer.
    function _attempt(Op op, Attack memory attack, uint256 which) internal {
        IndexToken token = IndexToken(list[which]);
        _prepare(op, list[which]);
        token.setReenter(attack.target, attack.data);
        _exec(op);
        assertEq(token.reenterTarget(), address(0), attack.name);
        if (attack.refused) {
            assertFalse(token.reenterOk(), attack.name);
            assertEq(bytes4(token.reenterResult()), REENTRANCY, attack.name);
        } else {
            assertTrue(token.reenterOk(), attack.name);
        }
    }

    function _matrix(Op op) internal {
        for (uint256 i; i < attacks.length; i++) {
            _attempt(op, attacks[i], 0);
        }
    }

    function testReentryDuringStart() public {
        // `start` pulls the first token of the pool, which `_attempt` arms.
        for (uint256 i; i < attacks.length; i++) {
            spare = _create(list, _equal(2), FEE, address(0), 0);
            IndexToken(list[0]).setReenter(attacks[i].target, attacks[i].data);
            pools.start(spare, _flat(2, 1e24), 1e24, FAR);
            _checkOutcome(attacks[i], IndexToken(list[0]));
        }
    }

    function _checkOutcome(Attack memory attack, IndexToken token) internal view {
        assertEq(token.reenterTarget(), address(0), attack.name);
        if (attack.refused) {
            assertFalse(token.reenterOk(), attack.name);
            assertEq(bytes4(token.reenterResult()), REENTRANCY, attack.name);
        } else {
            assertTrue(token.reenterOk(), attack.name);
        }
    }

    function testReentryDuringJoin() public {
        _matrix(Op.Join);
    }

    function testReentryDuringExit() public {
        _matrix(Op.Exit);
    }

    function testReentryDuringSwapPull() public {
        _matrix(Op.Swap);
    }

    /// The payment out of a swap is made under the lock as well as the pull.
    function testReentryDuringSwapPayment() public {
        for (uint256 i; i < attacks.length; i++) {
            IndexToken(list[1]).setReenter(attacks[i].target, attacks[i].data);
            _swapSingle(id, list[0], list[1], 1000e18, true);
            _checkOutcome(attacks[i], IndexToken(list[1]));
        }
    }

    function testReentryDuringDonate() public {
        _matrix(Op.Donate);
    }

    function testReentryDuringCollect() public {
        _matrix(Op.Collect);
    }

    function testReentryDuringClaim() public {
        _matrix(Op.Claim);
    }

    function testReentryDuringPayProtocol() public {
        _matrix(Op.PayProtocol);
    }

    /// After all of it the books still add up.
    function testSolventAfterEveryAttempt() public {
        _matrix(Op.PayProtocol);
        _matrix(Op.Join);
        address[] memory holders = new address[](1);
        holders[0] = address(this);
        _assertSolvent(list[0], holders);
        _assertSolvent(list[1], holders);
    }

    // ---------------------------------------------------------------- unknown and unstarted

    function _try(bytes memory data) internal returns (bool ok, bytes4 error) {
        bytes memory reason;
        (ok, reason) = address(pools).call(data);
        error = _selector(reason);
    }

    function _idCalls(uint256 pool) internal view returns (bytes[] memory calls) {
        calls = new bytes[](15);
        address[] memory one = new address[](1);
        one[0] = list[0];
        IndexPools.Step[] memory steps = _one(_step(pool, list[0], list[1], 1e18, true));
        calls[0] = abi.encodeCall(IndexPoolsAux.start, (pool, _flat(2, 1e24), 1e24, FAR));
        calls[1] = abi.encodeCall(IndexPoolsAux.join, (pool, 1e18, _maxes(2), FAR));
        calls[2] = abi.encodeCall(IndexPoolsAux.exit, (pool, 1e18, _zeros(2), _none(), FAR));
        calls[3] = abi.encodeCall(IndexPools.swap, (steps, bob, FAR));
        calls[4] = abi.encodeCall(IndexPoolsAux.donate, (pool, list[0], 1e18));
        calls[5] = abi.encodeCall(IndexPoolsAux.collect, (pool, one));
        calls[6] = abi.encodeCall(IndexPoolsAux.pool, (pool));
        calls[7] = abi.encodeCall(IndexPoolsAux.tokens, (pool));
        calls[8] = abi.encodeCall(IndexPoolsAux.weights, (pool));
        calls[9] = abi.encodeCall(IndexPoolsAux.balances, (pool));
        calls[10] = abi.encodeCall(IndexPoolsAux.unreleased, (pool, list[0]));
        calls[11] = abi.encodeCall(IndexPools.quoteSwap, (pool, list[0], list[1], 1e18, true));
        calls[12] = abi.encodeCall(IndexPoolsAux.previewJoin, (pool, 1e18));
        calls[13] = abi.encodeCall(IndexPoolsAux.previewExit, (pool, 1e18));
        calls[14] = abi.encodeCall(IndexPoolsAux.feesPerShare, (pool, list[0]));
    }

    function testUnknownIdOnEveryFunctionAndView() public {
        uint256[2] memory unknown = [uint256(0), pools.poolCount() + 1];
        for (uint256 k; k < 2; k++) {
            bytes[] memory calls = _idCalls(unknown[k]);
            for (uint256 i; i < calls.length; i++) {
                (bool ok, bytes4 error) = _try(calls[i]);
                assertFalse(ok, "reverts");
                assertEq(error, IndexPoolsState.UnknownPool.selector);
            }
            (bool fine, bytes4 other) =
                _try(abi.encodeCall(IndexPoolsAux.earned, (unknown[k], bob)));
            assertFalse(fine);
            assertEq(other, IndexPoolsState.UnknownPool.selector);
            assertEq(pools.totalSupply(unknown[k]), 0, "totalSupply is just zero");
        }
    }

    function testUnstartedPoolIsRefusedByEveryOperation() public {
        bytes[] memory calls = _idCalls(spare);
        // `start` is the creator's to call, so it is the one that works.
        for (uint256 i = 1; i < 6; i++) {
            (bool ok, bytes4 error) = _try(calls[i]);
            assertFalse(ok, "reverts");
            assertEq(error, IndexPoolsState.NotStarted.selector);
        }
        for (uint256 i = 12; i < 14; i++) {
            (bool ok, bytes4 error) = _try(calls[i]);
            assertFalse(ok, "reverts");
            assertEq(error, IndexPoolsState.NotStarted.selector);
        }
    }

    /// Spec: "unstarted pool on each". `swap` says `NotStarted`; `quoteSwap` should say the
    /// same, since a quote is a swap that is not made.
    function testQuoteOnAnUnstartedPoolIsNotStarted() public {
        bytes memory call =
            abi.encodeCall(IndexPools.quoteSwap, (spare, list[0], list[1], 1e18, true));
        (bool ok, bytes4 error) = _try(call);
        assertFalse(ok);
        assertEq(error, IndexPoolsState.NotStarted.selector);
    }

    function testViewsOnAnUnstartedPoolAreEmpty() public view {
        assertFalse(pools.pool(spare).started);
        assertEq(pools.totalSupply(spare), 0);
        assertEq(pools.balances(spare)[0], 0);
        assertEq(pools.unreleased(spare, list[0]), 0);
        assertEq(pools.feesPerShare(spare, list[0]), 0);
        assertEq(pools.earned(spare, bob)[0], 0);
    }

    // ---------------------------------------------------------------- fee-on-transfer

    function testFeeOnTransferRefusedWhereNetInIsPulled() public {
        IndexToken(list[0]).setFee(100);
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.swap(_one(_step(id, list[0], list[1], 100e18, true)), bob, FAR);
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.swap(_one(_step(id, list[0], list[1], 100e18, false)), bob, FAR);
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.join(id, 1e18, _maxes(2), FAR);
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.donate(id, list[0], 1e18);
    }

    function testFeeOnTransferRefusedAtStart() public {
        IndexToken(list[1]).setFee(100);
        vm.expectRevert(IndexPoolsState.TransferMismatch.selector);
        pools.start(spare, _flat(2, 1e24), 1e24, FAR);
    }

    /// A fee token that nets to nothing in a swap is never pulled, so the check never sees it:
    /// the middle token of a chain. Its pool books are what the steps said.
    function testFeeTokenOnlyInTheMiddleOfAChainIsNeverTransferred() public {
        address[] memory three = _tokens(_same(18, 3));
        uint256 ab =
            _poolWithTokens(_pairOf(three[0], three[1]), _equal(2), _units(9e4, 9e4), FEE);
        uint256 bc =
            _poolWithTokens(_pairOf(three[1], three[2]), _equal(2), _units(9e4, 9e4), FEE);
        IndexToken(three[1]).setFee(100);
        IndexPools.Step[] memory steps = _two(
            _step(ab, three[0], three[1], 100e18, true),
            _step(bc, three[1], three[2], pools.CHAIN(), true)
        );
        (, uint256[] memory outs) = _run(steps, bob);
        assertEq(_balanceOf(three[2], bob), outs[1]);
    }

    /// A fee token that is paid out reaches the recipient short; the contract's books still
    /// say what was paid. The shortfall is the recipient's.
    function testFeeTokenPaidOutIsShortAtTheRecipient() public {
        IndexToken(list[1]).setFee(100);
        (, uint256[] memory outs) = _run(_one(_step(id, list[0], list[1], 100e18, true)), bob);
        assertEq(_balanceOf(list[1], bob), outs[0] - outs[0] * 100 / 10_000, "short");
    }

    // ---------------------------------------------------------------- an issuer that burns

    /// A token whose issuer can burn from the contract. Two pools share it, so burning half of
    /// the contract's balance is not one pool's loss: whoever leaves first is paid in full,
    /// and the last pool's holders find the money gone, whichever pool it was "booked" to.
    function testIssuerBurnFallsOnTheLastToLeaveAcrossPools() public {
        address[] memory kits = _kits(_same(18, 2), KitLog(address(0)));
        _mint(kits[0], address(this), 1e30);
        _mint(kits[1], address(this), 1e30);
        uint256 poolA = _rawPool(kits, _flat(2, 1e22), 1e24);
        uint256 poolB = _rawPool(kits, _flat(2, 1e22), 1e24);
        _share(poolB).transfer(alice, 1e24 - pools.DEAD_SHARES());
        uint256 held = _balanceOf(kits[0], address(pools));
        KitToken(kits[0]).burnFrom(address(pools), held / 2);
        // A's holder leaves with everything A's books recorded, out of the shared balance.
        uint256 before = _balanceOf(kits[0], address(this));
        pools.exit(poolA, 1e24 - pools.DEAD_SHARES(), _zeros(2), _none(), FAR);
        assertGt(
            _balanceOf(kits[0], address(this)) - before, 99e20 * 99 / 100, "A paid in full"
        );
        // B's books say it holds 1e22 of the token; the contract holds less than a fifth.
        assertEq(pools.balances(poolB)[0], 1e22);
        assertLt(_balanceOf(kits[0], address(pools)), pools.balances(poolB)[0] / 4);
        uint256 theirs = _share(poolB).balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert();
        pools.exit(poolB, theirs, _zeros(2), _none(), FAR);
    }
}
