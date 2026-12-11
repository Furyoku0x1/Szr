// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "solady/tokens/ERC20.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexPoolsState } from "../src/index/pools/IndexPoolsState.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken } from "./utils/IndexWorld.sol";
import { IIndexPools } from "./utils/IndexPoolsWorld.sol";
import { IVenuePools, TestVenueAdapter } from "./utils/TestVenueAdapter.sol";
import {
    Call,
    CustodianActor,
    IndexPoolsCustodianWorld,
    MockMorphoCustodian,
    MockV4Custodian
} from "./IndexPoolsCustodianKit.t.sol";

/// @notice Drives an inner pool B and an outer pool A = [S_B, plain] with two venues under a
/// test adapter (revoked and approved again at random), collection, `toProtocol` and
/// take-and-return sequences. Checks C2 and C3 of
/// `index-custodians-v3.md` on every action (a failed check reverts, which fails the run).
contract CustodianHandler is Test {
    IIndexPools internal pools;
    address internal v4;
    address internal morpho;
    CustodianActor internal actor;
    CustodianActor internal actor2;
    address public col;
    uint256 public idB;
    uint256 public idA;
    address internal sB;
    address internal sA;
    address[] internal bToks;
    address internal plain;
    address[] internal people;
    address[] internal everyone;

    TestVenueAdapter internal adapter;
    bool public adapterApproved = true;
    mapping(address custodian => mapping(uint256 id => uint256[])) internal lastEarned;
    uint256 public flashes;
    uint256 public successes;
    uint256 public guarded;
    uint256 public sentToProtocol;
    uint256 public collectedFor;

    constructor(
        IIndexPools pools_,
        address v4_,
        address morpho_,
        TestVenueAdapter adapter_,
        CustodianActor actor_,
        CustodianActor actor2_,
        uint256 idB_,
        uint256 idA_,
        address[] memory people_,
        address[] memory extra_
    ) {
        pools = pools_;
        v4 = v4_;
        morpho = morpho_;
        adapter = adapter_;
        actor = actor_;
        actor2 = actor2_;
        col = makeAddr("collector");
        idB = idB_;
        idA = idA_;
        sB = pools_.pool(idB_).share;
        sA = pools_.pool(idA_).share;
        bToks = pools_.tokens(idB_);
        address[] memory aToks = pools_.tokens(idA_);
        plain = aToks[0] == sB ? aToks[1] : aToks[0];
        people = people_;
        everyone = people_;
        everyone.push(v4_);
        everyone.push(morpho_);
        everyone.push(col);
        everyone.push(address(this));
        everyone.push(address(actor_));
        everyone.push(address(actor2_));
        for (uint256 i; i < extra_.length; i++) {
            everyone.push(extra_[i]);
        }
        _remember(v4_);
        _remember(morpho_);
    }

    // ---------------------------------------------------------------- actions

    function swap(uint256 seed) external {
        uint256 id = seed % 2 == 0 ? idB : idA;
        address[] memory list = pools.tokens(id);
        uint256 i = (seed >> 8) % 2;
        uint256 amount = pools.balances(id)[i] * (1 + (seed >> 16) % 2000) / 100_000;
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, list[i], list[1 - i], amount, true, 0);
        uint256 before = _creditedAll(id, list[i]);
        try pools.swap(steps, address(this), type(uint256).max) {
            // No double earning: holders of the pool, and of the outer pool through its
            // pass-through, are credited at most the holder part of the fee, plus one unit
            // per holder and pool from rounding each view down separately.
            uint256 fee = (amount * pools.pool(id).swapFee + 1e18 - 1) / 1e18;
            uint256 holderFee = fee - fee * pools.PROTOCOL_CUT_BPS() / 10_000;
            uint256 credited = _creditedAll(id, list[i]) - before;
            assertLe(credited, holderFee + 2 * everyone.length, "credited beyond the fee");
        } catch { }
        _checkMonotone(address(0), 0);
    }

    /// Credited in `token` to holders of pool `id` and, for the inner pool, of the outer one.
    function _creditedAll(uint256 id, address token) internal view returns (uint256 total) {
        total = _creditedIn(id, token);
        if (id == idB) total += _creditedIn(idA, token);
    }

    /// What every holder of pool `id` is credited in `token` (its fee index).
    function _creditedIn(uint256 id, address token) internal view returns (uint256 total) {
        address[] memory fees = _feeTokens(id);
        uint256 k;
        while (fees[k] != token) k++;
        for (uint256 h; h < everyone.length; h++) {
            total += pools.earned(id, everyone[h])[k];
        }
    }

    /// C2: a transfer with a custodian on either side changes neither side's earned; any
    /// other transfer moves earned from one to the other without changing their sum.
    function transfer(uint256 seed, uint256 amount) external {
        uint256 id = seed % 2 == 0 ? idB : idA;
        address share = id == idB ? sB : sA;
        address from = _holder(seed >> 8);
        address to = _holder(seed >> 16);
        if (from == to) return;
        uint256 bal = ERC20(share).balanceOf(from);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        uint256[] memory f0 = pools.earned(id, from);
        uint256[] memory t0 = pools.earned(id, to);
        vm.prank(from);
        IndexShare(share).transfer(to, amount);
        uint256[] memory f1 = pools.earned(id, from);
        uint256[] memory t1 = pools.earned(id, to);
        bool custodial = pools.isVenue(from);
        if (pools.isVenue(to)) custodial = true;
        for (uint256 k; k < f0.length; k++) {
            if (custodial) {
                assertEq(f1[k], f0[k], "C2 sender");
                assertEq(t1[k], t0[k], "C2 receiver");
            } else {
                assertEq(f1[k] + t1[k], f0[k] + t0[k], "fees conserved");
            }
        }
        _checkMonotone(address(0), 0);
    }

    /// Takes shares of a pool from a custodian and returns them in one transaction, in one
    /// of ten modes (see `_plan`). Reverts `FlashedCustodian` exactly when the plan says so;
    /// on success the taker gained no credit on the units it held.
    function flash(uint256 seed, uint256 amount) external {
        _flash(seed % 2 == 1, (seed >> 8) % 10, amount);
    }

    function _flash(bool outer, uint256 mode, uint256 amount) internal {
        uint256 id = outer ? idA : idB;
        address share = outer ? sA : sB;
        (Call[] memory calls, bool expectRevert, bool keeps) = _plan(outer, mode, share, amount);
        if (calls.length == 0) return;
        uint256[] memory credit = pools.earned(id, address(actor));
        uint256 v4Bal = ERC20(share).balanceOf(v4);
        uint256 morphoBal = ERC20(share).balanceOf(morpho);
        flashes++;
        try actor.run(calls) {
            assertFalse(expectRevert, "guard missed a fee after a take");
            successes++;
            assertEq(ERC20(share).balanceOf(address(actor)), 0, "taker holds nothing after");
            uint256[] memory after_ = pools.earned(id, address(actor));
            for (uint256 k; k < after_.length; k++) {
                assertEq(after_[k], credit[k], "taker gained on the taken units");
            }
            if (keeps) {
                assertEq(ERC20(share).balanceOf(v4), v4Bal);
                assertEq(ERC20(share).balanceOf(morpho), morphoBal);
            }
        } catch (bytes memory err) {
            assertTrue(expectRevert, "guard tripped without a fee");
            assertEq(bytes4(err), IndexPoolsState.FlashedCustodian.selector);
            guarded++;
        }
        _checkMonotone(address(0), 0);
    }

    /// Modes. 0: take and return; 1: a swap on the pool between; 2: a swap on the other pool
    /// between (guarded only for the outer pool's shares); 3: the swap first; 4: a partial
    /// return, a swap, the rest; 5: the taker's own units into Morpho, a swap, the return to
    /// v4; 6: taken from Morpho, a swap, then v4 moves units into Morpho; 7: a swap, then
    /// v4 moves units into Morpho; 8: a Morpho flash loan, with a swap when `amount` is
    /// even; 9: the inner shares through a join and exit of the outer pool and back to v4,
    /// with an inner swap when `amount` is even.
    function _plan(bool outer, uint256 mode, address share, uint256 amount)
        internal
        view
        returns (Call[] memory calls, bool expectRevert, bool keeps)
    {
        address source = mode == 6 ? morpho : v4;
        if (mode == 8) source = morpho;
        uint256 cap = ERC20(share).balanceOf(source);
        if (mode == 5) cap = _min(cap, ERC20(share).balanceOf(address(actor2)));
        if (mode == 6) cap = _min(cap, ERC20(share).balanceOf(v4));
        if (cap < 2) return (calls, false, false);
        amount = bound(amount, 2, cap);
        Call memory same = _tinySwap(outer ? idA : idB);
        keeps = true;
        if (mode == 9) {
            if (outer) mode = 0;
            else return _poolsMovePlan(amount);
        }
        if (mode == 8) return (_morphoPlan(share, amount, same), amount % 2 == 0, true);
        if (mode == 6) {
            return (
                _unlocked(
                    _list3(
                        _takeFrom(morpho, share, amount),
                        same,
                        _takeFrom(v4, share, morpho, amount)
                    )
                ),
                true,
                true
            );
        }
        if (mode == 7) {
            return (_unlocked(_list2(same, _takeFrom(v4, share, morpho, amount))), false, false);
        }
        calls = _v4Plan(outer, mode, share, amount, same);
        expectRevert = mode == 1;
        if (mode == 2) expectRevert = outer;
        if (mode == 4) expectRevert = true;
        if (mode == 5) expectRevert = true;
    }

    function _v4Plan(bool outer, uint256 mode, address share, uint256 amount, Call memory same)
        internal
        view
        returns (Call[] memory)
    {
        Call memory take = _takeFrom(v4, share, amount);
        Call memory back = _to(share, v4, amount);
        if (mode == 0) return _unlocked(_list2(take, back));
        if (mode == 1) return _unlocked(_list3(take, same, back));
        if (mode == 2) return _unlocked(_list3(take, _tinySwap(outer ? idB : idA), back));
        if (mode == 3) return _unlocked(_list3(same, take, back));
        Call[] memory four = new Call[](4);
        four[0] = take;
        four[2] = same;
        four[3] = back;
        if (mode == 4) {
            four[1] = _to(share, v4, amount / 2);
            four[3] = _to(share, v4, amount - amount / 2);
        } else {
            Call[] memory own = new Call[](1);
            own[0] = _to(share, morpho, amount);
            four[1] = Call(address(actor2), abi.encodeCall(CustodianActor.run, (own)));
        }
        return _unlocked(four);
    }

    function _morphoPlan(address share, uint256 amount, Call memory same)
        internal
        view
        returns (Call[] memory calls)
    {
        Call[] memory inner = new Call[](amount % 2 == 0 ? 1 : 0);
        if (inner.length == 1) inner[0] = same;
        calls = new Call[](1);
        calls[0] = Call(
            morpho,
            abi.encodeCall(MockMorphoCustodian.flashLoan, (share, amount, abi.encode(inner)))
        );
    }

    /// Takes `amount` of S_B from v4, joins the outer pool with it, optionally swaps on the
    /// inner pool, exits (S_B cannot be deferred: `ShareDeferred`) and sends v4 what the join
    /// did not take plus what the exit paid. v4 ends short only by rounding, which stays in
    /// the outer pool.
    function _poolsMovePlan(uint256 amount) internal view returns (Call[] memory, bool, bool) {
        (uint256 s, uint256 pulled) = _joinSize(amount);
        if (s == 0) return (new Call[](0), false, false);
        bool swapped = amount % 2 == 0;
        Call[] memory calls = new Call[](swapped ? 5 : 4);
        uint256 at;
        calls[at++] = _takeFrom(v4, sB, amount);
        calls[at++] = _joinCall(s);
        if (swapped) calls[at++] = _tinySwap(idB);
        calls[at++] = _exitCall(s);
        calls[at++] = _to(sB, v4, amount - pulled + _exitOut(s, pulled));
        return (_unlocked(calls), swapped, false);
    }

    /// Outer shares bought by `amount` of S_B, and the S_B the join then takes.
    function _joinSize(uint256 amount) internal view returns (uint256 s, uint256 pulled) {
        uint256 shareIndex = pools.tokens(idA)[0] == sB ? 0 : 1;
        uint256 stored = pools.balances(idA)[shareIndex];
        uint256 supply = pools.totalSupply(idA);
        s = amount * supply / stored;
        pulled = (stored * s + supply - 1) / supply;
    }

    function _joinCall(uint256 s) internal view returns (Call memory) {
        uint256[] memory maxIn = _filled(2, type(uint256).max);
        return
            Call(address(pools), abi.encodeCall(pools.join, (idA, s, maxIn, type(uint256).max)));
    }

    /// The S_B an exit of `s` outer shares pays right after a join of `s` that took `pulled`.
    function _exitOut(uint256 s, uint256 pulled) internal view returns (uint256) {
        uint256 shareIndex = pools.tokens(idA)[0] == sB ? 0 : 1;
        uint256 stored = pools.balances(idA)[shareIndex];
        uint256 supply = pools.totalSupply(idA);
        return (stored + pulled) * s / (supply + s);
    }

    function _exitCall(uint256 s) internal view returns (Call memory) {
        address[] memory deferring = new address[](0);
        uint256[] memory minOut = new uint256[](2);
        return Call(
            address(pools),
            abi.encodeCall(pools.exit, (idA, s, minOut, deferring, type(uint256).max))
        );
    }

    function _takeFrom(address custodian, address share, uint256 amount)
        internal
        view
        returns (Call memory)
    {
        return _takeFrom(custodian, share, address(actor), amount);
    }

    function _takeFrom(address custodian, address share, address to, uint256 amount)
        internal
        pure
        returns (Call memory)
    {
        return Call(custodian, abi.encodeCall(MockV4Custodian.take, (share, to, amount)));
    }

    function _to(address share, address to, uint256 amount)
        internal
        pure
        returns (Call memory)
    {
        return Call(share, abi.encodeCall(ERC20.transfer, (to, amount)));
    }

    function _unlocked(Call[] memory calls) internal view returns (Call[] memory wrapped) {
        wrapped = new Call[](1);
        wrapped[0] = Call(v4, abi.encodeCall(MockV4Custodian.unlock, (abi.encode(calls))));
    }

    function _list2(Call memory a, Call memory b) internal pure returns (Call[] memory l) {
        l = new Call[](2);
        l[0] = a;
        l[1] = b;
    }

    function _list3(Call memory a, Call memory b, Call memory c)
        internal
        pure
        returns (Call[] memory l)
    {
        l = new Call[](3);
        l[0] = a;
        l[1] = b;
        l[2] = c;
    }

    function _filled(uint256 n, uint256 value) internal pure returns (uint256[] memory list) {
        list = new uint256[](n);
        for (uint256 i; i < n; i++) {
            list[i] = value;
        }
    }

    function _refill() internal {
        for (uint256 h; h < everyone.length; h++) {
            address who = everyone[h];
            if (who == v4) continue;
            if (ERC20(sB).balanceOf(who) < 2) continue;
            vm.prank(who);
            IndexShare(sB).transfer(v4, 2);
            return;
        }
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// Runs one passing and one guarded sequence on whatever state the run left, so a run
    /// can never pass without both outcomes having happened.
    function probe() external {
        if (ERC20(sB).balanceOf(v4) < 2) _refill();
        uint256 before = successes;
        uint256 guardedBefore = guarded;
        _flash(false, 0, type(uint256).max);
        _flash(false, 1, type(uint256).max);
        assertGt(successes, before, "no passing flash");
        assertGt(guarded, guardedBefore, "no guarded flash");
    }

    /// S2: an approved adapter is paid exactly the venue's earned; a revoked one is refused.
    function collectFor(uint256 seed) external {
        address c = seed % 2 == 0 ? v4 : morpho;
        uint256 id = (seed >> 8) % 2 == 0 ? idB : idA;
        address[] memory fees = _feeTokens(id);
        if (!adapterApproved) {
            vm.expectRevert(IndexPoolsState.NotAdapter.selector);
            adapter.collect(IVenuePools(address(pools)), id, c, fees, col);
            return;
        }
        uint256[] memory e0 = pools.earned(id, c);
        uint256[] memory before = _balances(fees, col);
        adapter.collect(IVenuePools(address(pools)), id, c, fees, col);
        uint256[] memory afterwards = _balances(fees, col);
        for (uint256 k; k < fees.length; k++) {
            assertEq(afterwards[k] - before[k], e0[k], "adapter paid exactly earned");
        }
        collectedFor++;
        _checkMonotone(c, id);
    }

    /// S2: with the adapter revoked, a venue's earned moves to the protocol's owed balance and
    /// nowhere else; while it is approved, `toProtocol` is refused.
    function toProtocol(uint256 seed) external {
        address c = seed % 2 == 0 ? v4 : morpho;
        uint256 id = (seed >> 8) % 2 == 0 ? idB : idA;
        address[] memory fees = _feeTokens(id);
        if (adapterApproved) {
            vm.expectRevert(IndexPoolsState.AdapterApproved.selector);
            pools.toProtocol(id, c, fees);
            return;
        }
        uint256[] memory e0 = pools.earned(id, c);
        uint256[] memory owed0 = _owed(fees);
        pools.toProtocol(id, c, fees);
        uint256[] memory owed1 = _owed(fees);
        for (uint256 k; k < fees.length; k++) {
            assertEq(pools.earned(id, c)[k], 0, "all sent");
            assertEq(owed1[k] - owed0[k], e0[k], "owed rose by exactly earned");
        }
        sentToProtocol++;
        _checkMonotone(c, id);
    }

    function toggleAdapter() external {
        adapterApproved = !adapterApproved;
        pools.setAdapter(address(adapter), adapterApproved);
    }

    function collect(uint256 seed) external {
        address who = seed % 2 == 0 ? people[0] : people[1];
        uint256 id = (seed >> 8) % 2 == 0 ? idB : idA;
        address[] memory fees = _feeTokens(id);
        uint256[] memory due = pools.earned(id, who);
        uint256[] memory held = _balances(fees, who);
        uint256[] memory colHeld = _balances(fees, col);
        vm.prank(who);
        uint256[] memory paid = pools.collect(id, fees);
        uint256[] memory heldAfter = _balances(fees, who);
        uint256[] memory colAfter = _balances(fees, col);
        for (uint256 k; k < fees.length; k++) {
            assertEq(paid[k], due[k], "views equal collect");
            // S1: an ordinary holder's earned is paid to itself, and to nobody else.
            assertEq(heldAfter[k] - held[k], paid[k], "S1 paid to the holder");
            assertEq(colAfter[k], colHeld[k], "S1 the adapter's sink got nothing");
        }
        _checkMonotone(address(0), 0);
    }

    /// S1: nobody, the approved adapter included, can collect for a holder that is not a
    /// venue, whether or not the adapter is approved; its earned and the sink are unchanged.
    function collectForNonVenue(uint256 seed) external {
        address who = _nonVenue(seed);
        uint256 id = (seed >> 8) % 2 == 0 ? idB : idA;
        address[] memory fees = _feeTokens(id);
        uint256[] memory e0 = pools.earned(id, who);
        uint256[] memory sink0 = _balances(fees, col);
        vm.expectRevert(IndexPoolsState.NotVenue.selector);
        adapter.collect(IVenuePools(address(pools)), id, who, fees, col);
        uint256[] memory e1 = pools.earned(id, who);
        uint256[] memory sink1 = _balances(fees, col);
        for (uint256 k; k < fees.length; k++) {
            assertEq(e1[k], e0[k], "S1 non-venue earned moved");
            assertEq(sink1[k], sink0[k], "S1 sink paid for a non-venue");
        }
    }

    function _nonVenue(uint256 seed) internal view returns (address) {
        uint256 k = seed % 4;
        if (k < 2) return people[k];
        return k == 2 ? address(actor) : address(this);
    }

    function warp(uint256 seed) external {
        vm.warp(block.timestamp + 1 hours + seed % 3 days);
        _checkMonotone(address(0), 0);
    }

    // ---------------------------------------------------------------- checks and helpers

    /// C3: outside its adapter's `collectFor` and `toProtocol`, a venue's earned never falls.
    /// `skipC` on `skipId` is the one the current action may lower.
    function _checkMonotone(address skipC, uint256 skipId) internal {
        _checkOne(v4, idB, skipC, skipId);
        _checkOne(v4, idA, skipC, skipId);
        _checkOne(morpho, idB, skipC, skipId);
        _checkOne(morpho, idA, skipC, skipId);
    }

    function _checkOne(address c, uint256 id, address skipC, uint256 skipId) internal {
        uint256[] memory now_ = pools.earned(id, c);
        uint256[] storage last = lastEarned[c][id];
        bool skip = c == skipC;
        if (id != skipId) skip = false;
        for (uint256 k; k < now_.length; k++) {
            if (!skip) assertGe(now_[k], last[k], "C3 custodian earned fell");
            last[k] = now_[k];
        }
    }

    function _remember(address c) internal {
        lastEarned[c][idB] = pools.earned(idB, c);
        lastEarned[c][idA] = pools.earned(idA, c);
    }

    function _tinySwap(uint256 id) internal view returns (Call memory) {
        address[] memory list = pools.tokens(id);
        uint256 i = list[0] == sB ? 1 : 0;
        uint256 amount = pools.balances(id)[i] / 10_000;
        IndexPools.Step[] memory steps = new IndexPools.Step[](1);
        steps[0] = IndexPools.Step(id, list[i], list[1 - i], amount, true, 0);
        return Call(
            address(pools),
            abi.encodeCall(pools.swap, (steps, address(this), type(uint256).max))
        );
    }

    function _holder(uint256 seed) internal view returns (address) {
        uint256 k = seed % 4;
        if (k < 2) return people[k];
        return k == 2 ? v4 : morpho;
    }

    function _feeTokens(uint256 id) internal view returns (address[] memory fees) {
        (bool ok, bytes memory data) =
            address(pools).staticcall(abi.encodeWithSignature("feeTokens(uint256)", id));
        assertTrue(ok);
        fees = abi.decode(data, (address[]));
    }

    function _unreleased(uint256 id, address[] memory fees)
        internal
        view
        returns (uint256[] memory out)
    {
        out = new uint256[](fees.length);
        for (uint256 k; k < fees.length; k++) {
            out[k] = pools.unreleased(id, fees[k]);
        }
    }

    function _owed(address[] memory fees) internal view returns (uint256[] memory out) {
        out = new uint256[](fees.length);
        for (uint256 k; k < fees.length; k++) {
            out[k] = pools.owed(fees[k]);
        }
    }

    function _balances(address[] memory fees, address who)
        internal
        view
        returns (uint256[] memory out)
    {
        out = new uint256[](fees.length);
        for (uint256 k; k < fees.length; k++) {
            out[k] = ERC20(fees[k]).balanceOf(who);
        }
    }
}

/// @notice Venue invariant suite (specs `index-custodians-v3.md` C1-C4 and
/// `index-venue-adapters.md` S1-S5): solvency and no singleton earnings with venues, an
/// adapter that is revoked and approved again, and take-and-return sequences; venue status
/// never ends and an adapter is approved exactly when the handler last left it so.
contract IndexPoolsCustodianInvariantTest is IndexPoolsCustodianWorld {
    CustodianHandler internal handler;
    uint256 internal idB;
    uint256 internal idA;
    address[] internal holders;
    address[] internal toks;

    function setUp() public override {
        super.setUp();
        address[] memory bToks;
        (idB, bToks) = _plainForActor();
        address sB = _shareOf(idB);
        address plain = address(new IndexToken(18));
        IndexToken(plain).mint(address(this), 1e40);
        IndexToken(plain).approve(address(pools), type(uint256).max);
        IndexShare(sB).approve(address(pools), type(uint256).max);
        address[] memory listA = _pairSorted(sB, plain);
        idA = _create(listA, _equal(2), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 1e23;
        amounts[1] = 1e23;
        pools.start(idA, amounts, 1e24, FAR);
        _arm(actor, _two(plain, sB), address(pools));
        _arm(actor, _two(sB, _shareOf(idA)), address(morpho));
        _spread(sB, _shareOf(idA));
        IndexShare(sB).transfer(address(actor2), 1e22);
        IndexShare(_shareOf(idA)).transfer(address(actor2), 1e22);
        handler = new CustodianHandler(
            pools,
            address(v4),
            address(morpho),
            venueAdapter,
            actor,
            actor2,
            idB,
            idA,
            _two(alice, bob),
            _two(address(this), DEAD_)
        );
        _feedHandler(bToks, plain, sB);
        liquidity.setManager(address(handler));
        toks = new address[](4);
        toks[0] = bToks[0];
        toks[1] = bToks[1];
        toks[2] = plain;
        toks[3] = sB;
        _holdersList();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](10);
        selectors[0] = CustodianHandler.swap.selector;
        selectors[1] = CustodianHandler.transfer.selector;
        selectors[2] = CustodianHandler.flash.selector;
        selectors[3] = CustodianHandler.collectFor.selector;
        selectors[4] = CustodianHandler.collect.selector;
        selectors[5] = CustodianHandler.toProtocol.selector;
        selectors[6] = CustodianHandler.toggleAdapter.selector;
        selectors[7] = CustodianHandler.warp.selector;
        // Flash sequences are the point of the suite: twice the weight of any other action.
        selectors[8] = CustodianHandler.flash.selector;
        selectors[9] = CustodianHandler.collectForNonVenue.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// Each run ends with one passing and one guarded sequence on the state it reached, so
    /// the suite cannot pass with the guard never exercised.
    function afterInvariant() public {
        handler.probe();
        assertGt(handler.successes(), 0);
        assertGt(handler.guarded(), 0);
    }

    function _spread(address sB, address sA) internal {
        address[4] memory to = [alice, bob, address(v4), address(morpho)];
        for (uint256 i; i < 4; i++) {
            IndexShare(sB).transfer(to[i], 1e23);
            IndexShare(sA).transfer(to[i], 1e23);
        }
    }

    function _feedHandler(address[] memory bToks, address plain, address sB) internal {
        address h = address(handler);
        IndexToken(bToks[0]).mint(h, 1e40);
        IndexToken(bToks[1]).mint(h, 1e40);
        IndexToken(plain).mint(h, 1e40);
        IndexShare(sB).transfer(h, 1e23);
        address[4] memory list = [bToks[0], bToks[1], plain, sB];
        vm.startPrank(h);
        for (uint256 i; i < 4; i++) {
            ERC20(list[i]).approve(address(pools), type(uint256).max);
        }
        vm.stopPrank();
    }

    function _holdersList() internal {
        holders.push(alice);
        holders.push(bob);
        holders.push(address(v4));
        holders.push(address(morpho));
        holders.push(address(actor));
        holders.push(address(actor2));
        holders.push(handler.col());
        holders.push(address(handler));
        holders.push(address(this));
        holders.push(DEAD_);
    }

    address internal constant DEAD_ = 0x000000000000000000000000000000000000dEaD;

    /// C1: everything booked in each token is covered, and the singleton never earns.
    function invariant_solvent() public view {
        uint256[] memory ids = new uint256[](2);
        ids[0] = idB;
        ids[1] = idA;
        for (uint256 i; i < toks.length; i++) {
            _assertCovered(toks[i], ids, holders);
        }
    }

    /// C4: venue status never ends, ordinary holders never get it, and the adapter is
    /// approved exactly when the handler last left it so.
    function invariant_venuesAndAdapter() public view {
        assertTrue(pools.isVenue(address(v4)));
        assertTrue(pools.isVenue(address(morpho)));
        assertFalse(pools.isVenue(address(0)));
        assertFalse(pools.isVenue(alice));
        assertFalse(pools.isVenue(handler.col()));
        assertEq(pools.isAdapter(address(venueAdapter)), handler.adapterApproved());
    }
}
