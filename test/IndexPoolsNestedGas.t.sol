// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { console } from "forge-std/console.sol";
import { IndexPools } from "../src/index/pools/IndexPools.sol";
import { IndexShare } from "../src/index/pools/IndexShare.sol";
import { IndexToken, RuleProbe } from "./utils/IndexWorld.sol";
import { IndexPoolsNestedWorld } from "./utils/IndexPoolsNestedWorld.sol";

/// @notice Measured gas (spec "Tests required" 6, `gasleft()` around one call, every address
/// made cold first) for nested pools, printed as tables. Typical: two 4-token inner pools that
/// share 2 tokens under an outer pool of both shares and a plain token (9 fee tokens). Worst:
/// two 8-token inner pools sharing 2 tokens under an outer pool of both shares only (16 fee
/// tokens). Run on both profiles; nothing here asserts a gas figure except sanity bounds.
contract IndexPoolsNestedGasTest is IndexPoolsNestedWorld {
    uint256 internal constant ROWS = 11;
    uint256 internal constant COLD_ROWS = 10;
    uint256 internal constant SINGLE_CAP = 16_777_216;
    uint256 internal constant SPLIT_CAP = 8_000_000;

    uint256 internal idB1;
    uint256 internal idB2;
    uint256 internal idA;
    uint256 internal idP;
    address[] internal innerList1;
    address[] internal innerList2;
    address[] internal allTokens;
    address internal shareA;
    string[ROWS] internal labels;
    string[COLD_ROWS] internal coldLabels;

    // ---------------------------------------------------------------- rigs

    /// `n1` and `n2` tokens in the inner pools, `shared` of them in both; `withPlain` adds a
    /// plain token to the outer pool.
    function _rig(uint256 n1, uint256 n2, uint256 shared, bool withPlain) internal {
        uint8[] memory places = _same(18, n1 + n2 - shared);
        address[] memory list = _tokens(places);
        innerList1 = _slice(list, 0, n1);
        innerList2 = _slice(list, n1 - shared, n2);
        idB1 = _poolWithTokens(innerList1, _equal(n1), _full(n1), FEE);
        idB2 = _poolWithTokens(innerList2, _equal(n2), _full(n2), FEE);
        address sb1 = pools.pool(idB1).share;
        address sb2 = pools.pool(idB2).share;
        IndexShare(sb1).approve(address(pools), type(uint256).max);
        IndexShare(sb2).approve(address(pools), type(uint256).max);
        _makeOuter(sb1, sb2, withPlain);
        _makePlain();
        _seedHolders();
        _collectTokens(list, sb1, sb2);
    }

    function _slice(address[] memory list, uint256 from, uint256 count)
        internal
        pure
        returns (address[] memory out)
    {
        out = new address[](count);
        for (uint256 i; i < count; i++) {
            out[i] = list[from + i];
        }
    }

    function _full(uint256 count) internal pure returns (uint256[] memory out) {
        out = new uint256[](count);
        for (uint256 i; i < count; i++) {
            out[i] = 1_000_000;
        }
    }

    function _makeOuter(address sb1, address sb2, bool withPlain) internal {
        address[] memory list;
        uint256[] memory weights;
        if (withPlain) {
            address plain = address(new IndexToken(18));
            IndexToken(plain).mint(address(this), 1e30);
            list = _tripleSorted(sb1, sb2, plain);
            weights = _weights3();
        } else {
            list = _pairSorted(sb1, sb2);
            weights = _equal(2);
        }
        idA = _create(list, weights, FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](list.length);
        for (uint256 i; i < list.length; i++) {
            amounts[i] = pools.idOf(list[i]) != 0 ? 1e23 : 1e24;
        }
        _startMixed(idA, amounts, 1e24);
        shareA = pools.pool(idA).share;
    }

    function _makePlain() internal {
        address[] memory list = _tokens(_pair(18, 18));
        idP = _poolWithTokens(list, _equal(2), _units(1_000_000, 1_000_000), FEE);
    }

    /// Alice holds a lot of the outer share and bob a single unit.
    function _seedHolders() internal {
        _share(idA).transfer(alice, 1e23);
        _share(idA).transfer(bob, 1);
        _share(idP).transfer(alice, 1e23);
        _share(idP).transfer(bob, 1);
    }

    function _collectTokens(address[] memory list, address sb1, address sb2) internal {
        for (uint256 i; i < list.length; i++) {
            allTokens.push(list[i]);
        }
        allTokens.push(sb1);
        allTokens.push(sb2);
        allTokens.push(shareA);
        address[] memory outer = pools.tokens(idA);
        for (uint256 i; i < outer.length; i++) {
            allTokens.push(outer[i]);
        }
        address[] memory plain = pools.tokens(idP);
        allTokens.push(plain[0]);
        allTokens.push(plain[1]);
        allTokens.push(pools.pool(idP).share);
    }

    /// Every token of both inner pools is the input of one swap, so each earns a fee.
    function _feesOnAll() internal {
        _feesOn(idB1, innerList1);
        _feesOn(idB2, innerList2);
    }

    function _feesOn(uint256 id, address[] memory list) internal {
        for (uint256 i; i < list.length; i++) {
            _swapSingle(id, list[i], list[(i + 1) % list.length], 1e20, true);
        }
    }

    // ---------------------------------------------------------------- measuring

    function _measure(address from, address target, bytes memory data)
        internal
        returns (uint256 gas)
    {
        for (uint256 i; i < allTokens.length; i++) {
            vm.cool(allTokens[i]);
        }
        vm.cool(address(pools));
        vm.cool(pools.aux());
        vm.prank(from);
        uint256 start = gasleft();
        (bool ok,) = target.call(data);
        gas = start - gasleft();
        assertTrue(ok, "measured call failed");
    }

    function _transferGas(address to) internal returns (uint256) {
        return _measure(alice, shareA, abi.encodeCall(ERC20.transfer, (to, 1e18)));
    }

    /// The four transfer cases, each from the same warm-up: fees on every inner token, then
    /// one transfer that settles alice and bob (and brings the outer pool up to date).
    function _transferRows(uint256[ROWS] memory used) internal {
        uint256 snap = vm.snapshotState();
        _feesOnAll();
        vm.prank(alice);
        ERC20(shareA).transfer(bob, 1e18);
        used[0] = _transferGas(bob);
        vm.revertToState(snap);
        _feesOnAll();
        vm.prank(alice);
        ERC20(shareA).transfer(bob, 1e18);
        _feesOnAll();
        used[1] = _transferGas(bob);
        vm.revertToState(snap);
        _feesOnAll();
        vm.prank(alice);
        ERC20(shareA).transfer(bob, 1e18);
        used[2] = _transferGas(makeAddr("fresh"));
        vm.revertToState(snap);
        _feesOnAll();
        vm.prank(alice);
        ERC20(shareA).transfer(bob, 1e18);
        _feesOnAll();
        used[3] = _transferGas(makeAddr("fresh"));
        vm.revertToState(snap);
    }

    function _actionRows(uint256[ROWS] memory used) internal {
        uint256 snap = vm.snapshotState();
        _feesOnAll();
        vm.prank(alice);
        ERC20(shareA).transfer(bob, 1e18);
        _feesOnAll();
        uint256 count = pools.tokens(idA).length;
        bytes memory join = abi.encodeCall(pools.join, (idA, 1e20, _maxes(count), FAR));
        used[4] = _measure(address(this), address(pools), join);
        vm.revertToState(snap);
        _feesOnAll();
        _feesOnAll();
        bytes memory exit_ =
            abi.encodeCall(pools.exit, (idA, 1e20, _zeros(count), _none(), FAR));
        used[5] = _measure(address(this), address(pools), exit_);
        vm.revertToState(snap);
        _feesOnAll();
        used[6] = _measure(address(this), address(pools), _swapA());
        vm.revertToState(snap);
        used[7] = _measure(address(this), address(pools), _swapPlain(idB1, innerList1));
        used[8] = _measure(address(this), address(pools), _swapPlain(idP, pools.tokens(idP)));
        vm.revertToState(snap);
        _feesOnAll();
        used[9] = _measure(alice, address(pools), _collectA());
        vm.revertToState(snap);
        used[10] = _measure(alice, pools.pool(idP).share, _plainTransfer());
    }

    function _swapA() internal view returns (bytes memory) {
        address[] memory own = pools.tokens(idA);
        address shareIn = pools.pool(idB1).share;
        address out = own[0] == shareIn ? own[1] : own[0];
        IndexPools.Step[] memory steps = _singleStep(idA, shareIn, out, 1e20, true);
        return abi.encodeCall(pools.swap, (steps, address(this), FAR));
    }

    function _swapPlain(uint256 id, address[] memory list)
        internal
        view
        returns (bytes memory)
    {
        IndexPools.Step[] memory steps = _singleStep(id, list[0], list[1], 1e20, true);
        return abi.encodeCall(pools.swap, (steps, address(this), FAR));
    }

    function _collectA() internal view returns (bytes memory) {
        return abi.encodeCall(pools.collect, (idA, nested.feeTokens(idA)));
    }

    function _plainTransfer() internal pure returns (bytes memory) {
        return abi.encodeCall(ERC20.transfer, (address(0xB0B), 1e18));
    }

    // ---------------------------------------------------------------- the tables

    function _print(string memory title, uint256[ROWS] memory used) internal {
        labels[0] = "transfer outer share, repeat receiver, no pending inner fees";
        labels[1] = "transfer outer share, repeat receiver, pending inner fees";
        labels[2] = "transfer outer share, first-time receiver, no pending inner fees";
        labels[3] = "transfer outer share, first-time receiver, pending inner fees";
        labels[4] = "join outer pool (pending inner fees)";
        labels[5] = "exit outer pool (pending inner fees)";
        labels[6] = "swap on outer pool, S_B in (pending inner fees)";
        labels[7] = "swap on inner pool B1 (plain pool, no inner shares)";
        labels[8] = "swap on plain pool P";
        labels[9] = "collect all fee tokens of the outer pool (pending)";
        labels[10] = "transfer a plain pool's share, repeat receiver (first: 0xB0B)";
        console.log(title);
        for (uint256 i; i < ROWS; i++) {
            console.log(string.concat("  ", labels[i], ": ", vm.toString(used[i])));
        }
    }

    function testGasTypical() public {
        _rig(4, 4, 2, true);
        assertEq(nested.feeTokens(idA).length, 9);
        uint256[ROWS] memory used;
        _transferRows(used);
        _actionRows(used);
        _print(
            "GAS typical: two 4-token inner pools sharing 2, outer {S_B1,S_B2,plain}, 9 fee tokens",
            used
        );
        assertGt(used[3], used[0], "a first-time receiver costs more");
    }

    function testGasWorst() public {
        _rig(8, 8, 2, false);
        assertEq(nested.feeTokens(idA).length, 16);
        uint256[ROWS] memory used;
        _transferRows(used);
        _actionRows(used);
        _print(
            "GAS worst: two 8-token inner pools sharing 2, outer {S_B1,S_B2}, 16 fee tokens",
            used
        );
        assertGt(used[3], used[0], "a first-time receiver costs more");
    }

    // ---------------------------------------------------------------- cold worst (X and Y)

    /// Whether the tests run under Amsterdam's gas rules, read from what a new storage slot
    /// costs (about 48,000 today, 131,000 under EIP-8037), matching `IndexWorld._isAmsterdam`.
    function _isAmsterdam() internal returns (bool) {
        RuleProbe probe = new RuleProbe();
        uint256 before = gasleft();
        probe.write();
        return before - gasleft() > 100_000;
    }

    function _measureCold(address from, address target, bytes memory data)
        internal
        returns (uint256 gas)
    {
        for (uint256 i; i < allTokens.length; i++) {
            vm.cool(allTokens[i]);
        }
        vm.cool(address(pools));
        vm.cool(pools.aux());
        vm.cool(pools.shareImplementation());
        vm.prank(from);
        uint256 start = gasleft();
        (bool ok,) = target.call(data);
        gas = start - gasleft();
        assertTrue(ok, "measured cold call failed");
    }

    /// Shape X: two 8-token inner pools on the same 8 tokens, outer = 2 shares + 6 plain
    /// tokens (16 fee tokens total, 16 inner tokens total). Nothing synced or settled yet;
    /// donations due on every outer and inner token.
    function _rigColdX(address actor, address joiner)
        internal
        returns (address firstInnerShare)
    {
        delete allTokens;
        address[] memory innerToks = _tokens(_same(18, 8));
        uint256[] memory innerIds = new uint256[](2);
        innerIds[0] = _poolWithTokens(innerToks, _equal(8), _full(8), FEE);
        innerIds[1] = _poolWithTokens(innerToks, _equal(8), _full(8), FEE);
        address[] memory innerShares = new address[](2);
        innerShares[0] = pools.pool(innerIds[0]).share;
        innerShares[1] = pools.pool(innerIds[1]).share;
        firstInnerShare = innerShares[0];

        address[] memory outerPlains = _tokens(_same(18, 6));
        _fundAll(address(this), outerPlains, 1e30);
        address[] memory outerList = _combineOuter(innerShares, outerPlains);
        _startColdOuter(outerList, innerIds, innerShares, innerToks, outerPlains, actor, joiner);
    }

    /// Shape Y: eight 2-token inner pools over 8 tokens, outer = 8 shares (16 fee tokens
    /// total, 16 inner tokens total). Nothing synced or settled yet; donations due on every
    /// outer and inner token.
    function _rigColdY(address actor, address joiner)
        internal
        returns (address firstInnerShare)
    {
        delete allTokens;
        address[] memory innerToks = _tokens(_same(18, 8));
        uint256[] memory innerIds = new uint256[](8);
        address[] memory innerShares = new address[](8);
        for (uint256 k; k < 8; k++) {
            address[] memory pair = _pairSorted(innerToks[k], innerToks[(k + 1) % 8]);
            innerIds[k] = _poolWithTokens(pair, _equal(2), _units(1_000_000, 1_000_000), FEE);
            innerShares[k] = pools.pool(innerIds[k]).share;
        }
        firstInnerShare = innerShares[0];

        address[] memory outerList = _sort(innerShares);
        _startColdOuter(outerList, innerIds, innerShares, innerToks, _none(), actor, joiner);
    }

    function _combineOuter(address[] memory innerShares, address[] memory outerPlains)
        internal
        pure
        returns (address[] memory)
    {
        address[] memory raw = new address[](innerShares.length + outerPlains.length);
        for (uint256 i; i < innerShares.length; i++) {
            raw[i] = innerShares[i];
        }
        for (uint256 i; i < outerPlains.length; i++) {
            raw[innerShares.length + i] = outerPlains[i];
        }
        return _sort(raw);
    }

    function _startColdOuter(
        address[] memory outerList,
        uint256[] memory innerIds,
        address[] memory innerShares,
        address[] memory innerToks,
        address[] memory outerPlains,
        address actor,
        address joiner
    ) internal {
        for (uint256 i; i < innerShares.length; i++) {
            IndexShare(innerShares[i]).approve(address(pools), type(uint256).max);
        }
        idA = _create(outerList, _equal(outerList.length), FEE, address(0), 0);
        uint256[] memory amounts = new uint256[](outerList.length);
        for (uint256 i; i < outerList.length; i++) {
            amounts[i] = pools.idOf(outerList[i]) != 0 ? 1e23 : 1e24;
        }
        _startMixed(idA, amounts, 1e24);
        shareA = pools.pool(idA).share;
        assertEq(nested.feeTokens(idA).length, 16, "cold worst expects 16 fee tokens");

        _recordColdTokens(innerToks, outerList);
        _seedColdActors(innerShares, outerPlains, outerList, actor, joiner);
        _donateAllCold(innerIds, outerList);
        vm.warp(block.timestamp + pools.DONATION_RELEASE());
    }

    function _recordColdTokens(address[] memory innerToks, address[] memory outerList)
        internal
    {
        for (uint256 i; i < innerToks.length; i++) {
            allTokens.push(innerToks[i]);
        }
        for (uint256 i; i < outerList.length; i++) {
            allTokens.push(outerList[i]);
        }
        allTokens.push(shareA);
    }

    function _seedColdActors(
        address[] memory innerShares,
        address[] memory outerPlains,
        address[] memory outerList,
        address actor,
        address joiner
    ) internal {
        // Transfers happen while every fps is 0, so neither actor is settled on A or any inner
        // share, and actor holds zero plain tokens.
        _share(idA).transfer(actor, 1e23);
        for (uint256 i; i < innerShares.length; i++) {
            IndexShare(innerShares[i]).transfer(actor, 1e22);
            IndexShare(innerShares[i]).transfer(joiner, 1e22);
        }
        for (uint256 i; i < outerPlains.length; i++) {
            IndexToken(outerPlains[i]).mint(joiner, 1e24);
        }
        _approveAll(joiner, outerList);
    }

    function _donateAllCold(uint256[] memory innerIds, address[] memory outerList) internal {
        for (uint256 k; k < innerIds.length; k++) {
            address[] memory bToks = pools.tokens(innerIds[k]);
            for (uint256 i; i < bToks.length; i++) {
                pools.donate(innerIds[k], bToks[i], 10_000e18);
            }
        }
        for (uint256 i; i < outerList.length; i++) {
            uint256 amt = pools.idOf(outerList[i]) != 0 ? 1e21 : 10_000e18;
            pools.donate(idA, outerList[i], amt);
        }
    }

    function _coldSingleRows(
        address actor,
        address joiner,
        address[] memory own,
        address[] memory fees,
        uint256[COLD_ROWS] memory used
    ) internal {
        uint256 snap = vm.snapshotState();
        used[0] = _measureCold(
            actor,
            address(pools),
            abi.encodeCall(pools.exit, (idA, 1e20, _zeros(own.length), _none(), FAR))
        );
        vm.revertToState(snap);
        used[1] = _measureCold(
            actor,
            address(pools),
            abi.encodeCall(pools.exit, (idA, 1e20, _zeros(own.length), _plainOf(own), FAR))
        );
        vm.revertToState(snap);
        used[2] =
            _measureCold(actor, address(pools), abi.encodeCall(pools.collect, (idA, fees)));
        vm.revertToState(snap);
        used[3] = _measureCold(
            joiner,
            address(pools),
            abi.encodeCall(pools.join, (idA, 1e20, _maxes(own.length), FAR))
        );
        vm.revertToState(snap);
        used[4] = _measureCold(
            actor, shareA, abi.encodeCall(ERC20.transfer, (makeAddr("coldFresh"), 1e18))
        );
        vm.revertToState(snap);
    }

    function _coldSplitRows(
        address actor,
        address firstInnerShare,
        address[] memory own,
        address[] memory fees,
        uint256[COLD_ROWS] memory used
    ) internal {
        uint256 snap = vm.snapshotState();
        used[5] = _measureCold(
            actor, address(pools), abi.encodeCall(pools.collect, (idA, _none()))
        );
        used[6] = _measureCold(
            actor, address(pools), abi.encodeCall(pools.collect, (idA, _slice(fees, 0, 8)))
        );
        used[7] = _measureCold(
            actor, address(pools), abi.encodeCall(pools.collect, (idA, _slice(fees, 8, 8)))
        );
        // Inner shares cannot be deferred (`ShareDeferred`): defer the plain tokens only.
        address[] memory plain = _plainOf(own);
        used[8] = _measureCold(
            actor,
            address(pools),
            abi.encodeCall(pools.exit, (idA, 1e20, _zeros(own.length), plain, FAR))
        );
        // Shape Y has no plain token, so its claim row claims nothing.
        address claimed = plain.length == 0 ? firstInnerShare : plain[0];
        if (plain.length != 0) assertGt(pools.deferred(actor, claimed), 0, "deferred > 0");
        used[9] = _measureCold(
            actor, address(pools), abi.encodeWithSignature("claim(address)", claimed)
        );
        assertEq(pools.deferred(actor, claimed), 0, "claim cleared the deferred token");
        vm.revertToState(snap);
    }

    function _plainOf(address[] memory own) internal view returns (address[] memory plain) {
        uint256 n;
        for (uint256 i; i < own.length; i++) {
            if (pools.idOf(own[i]) == 0) n++;
        }
        plain = new address[](n);
        n = 0;
        for (uint256 i; i < own.length; i++) {
            if (pools.idOf(own[i]) != 0) continue;
            plain[n] = own[i];
            n++;
        }
    }

    function _printCold(string memory title, uint256[COLD_ROWS] memory used, bool amsterdam)
        internal
    {
        coldLabels[0] = "single: exit all paid";
        coldLabels[1] = "single: exit deferring every plain token";
        coldLabels[2] = "single: collect all 16";
        coldLabels[3] = "single: join by fresh joiner";
        coldLabels[4] = "single: first transfer of outer share to fresh receiver";
        coldLabels[5] = "split: collect(id, [])";
        coldLabels[6] = "split: collect first 8";
        coldLabels[7] = "split: collect last 8";
        coldLabels[8] = "split: exit deferring every plain token";
        coldLabels[9] = "split: claim of one plain token (Y: none deferred)";
        console.log(title);
        for (uint256 i; i < COLD_ROWS; i++) {
            console.log(string.concat("  ", coldLabels[i], ": ", vm.toString(used[i])));
        }
        if (!amsterdam) return;
        for (uint256 i; i < 5; i++) {
            assertLt(used[i], SINGLE_CAP, "single call exceeds 16,777,216 on Amsterdam");
        }
        for (uint256 i = 5; i < COLD_ROWS; i++) {
            assertLt(used[i], SPLIT_CAP, "split piece exceeds 8,000,000 on Amsterdam");
        }
    }

    function testGasColdWorst() public {
        bool amsterdam = _isAmsterdam();
        address actor = makeAddr("coldActor");
        address joiner = makeAddr("coldJoiner");
        uint256 baseSnap = vm.snapshotState();

        address firstShareX = _rigColdX(actor, joiner);
        uint256[COLD_ROWS] memory usedX;
        address[] memory ownX = pools.tokens(idA);
        address[] memory feesX = nested.feeTokens(idA);
        _coldSingleRows(actor, joiner, ownX, feesX, usedX);
        _coldSplitRows(actor, firstShareX, ownX, feesX, usedX);
        _printCold(
            "GAS cold worst shape X: two 8-token inners, outer 2 shares + 6 plain (16 fees)",
            usedX,
            amsterdam
        );

        vm.revertToState(baseSnap);

        address firstShareY = _rigColdY(actor, joiner);
        uint256[COLD_ROWS] memory usedY;
        address[] memory ownY = pools.tokens(idA);
        address[] memory feesY = nested.feeTokens(idA);
        _coldSingleRows(actor, joiner, ownY, feesY, usedY);
        _coldSplitRows(actor, firstShareY, ownY, feesY, usedY);
        _printCold(
            "GAS cold worst shape Y: eight 2-token inners over 8, outer 8 shares (16 fees)",
            usedY,
            amsterdam
        );
    }
}
