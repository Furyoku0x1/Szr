// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";
import { IndexPool } from "../src/index/IndexPool.sol";
import { IndexToken } from "./utils/IndexWorld.sol";

/// The outsider: holds no shares at the start, then swaps both ways, joins, exits, donates
/// and lets time pass as the fuzzer likes. Refused calls are caught: refusing is allowed.
contract OutsiderHandler is Test {
    uint256 internal constant FAR = type(uint256).max;

    IndexPool internal pool;
    address[] internal list;
    uint256 internal count;
    uint256 public filled;

    constructor(IndexPool pool_) {
        pool = pool_;
        list = pool_.tokens();
        count = list.length;
        for (uint256 index; index < count; index++) {
            IndexToken(list[index]).approve(address(pool_), FAR);
        }
    }

    function swap(uint256 seed, uint256 amount, bool exactIn) external {
        uint256 i = seed % count;
        uint256 o = (i + 1 + (seed >> 8) % (count - 1)) % count;
        uint256[] memory held = pool.balances();
        uint256 top = (exactIn ? held[i] : held[o]) * 3 / 10;
        // Half the time near the smallest trade, where the old exploit lived.
        uint256 smallest = _smallest(exactIn ? i : o);
        if ((seed >> 16) % 2 == 0) top = top < 1000 * smallest ? top : 1000 * smallest;
        amount = bound(amount, 1, top + 1);
        uint256 limit = exactIn ? 0 : FAR;
        try pool.swap(list[i], list[o], amount, exactIn, limit, address(this), FAR) {
            filled++;
        } catch { }
    }

    function join(uint256 shares) external {
        shares = bound(shares, 1, pool.totalSupply() / 2 + 1);
        try pool.join(shares, _maxes(), FAR) {
            filled++;
        } catch { }
    }

    function exit(uint256 shares) external {
        uint256 held = pool.balanceOf(address(this));
        if (held == 0) return;
        shares = bound(shares, 1, held);
        try pool.exit(shares, new uint256[](count), new address[](0), FAR) {
            filled++;
        } catch { }
    }

    function donate(uint256 index, uint256 amount) external {
        index = index % count;
        amount = bound(amount, 1, pool.balances()[index] / 10 + 1);
        try pool.donate(list[index], amount) {
            filled++;
        } catch { }
    }

    function warp(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 1, 2 days));
    }

    /// One unit of the smallest trade, `MIN_TRADE` in 18 decimals, in raw units.
    function _smallest(uint256 index) internal view returns (uint256) {
        uint256 scale = 10 ** (18 - IndexToken(list[index]).decimals());
        if (scale >= 1e6) return 1;
        return 1e6 / scale;
    }

    function _maxes() internal view returns (uint256[] memory list_) {
        list_ = new uint256[](count);
        for (uint256 index; index < count; index++) {
            list_[index] = FAR;
        }
    }
}

/// @dev `docs/specs/index-pool-math-tests.md`, section D, as an invariant: whatever the
/// outsider has done, exiting all it holds leaves it never ahead in one token while behind
/// in none. Each configuration is its own suite below.
abstract contract OutsiderInvariantBase is Test {
    uint256 internal constant FAR = type(uint256).max;
    uint256 internal constant FUNDS = 1e40;

    IndexPool internal pool;
    OutsiderHandler internal handler;
    address[] internal list;
    uint256[] internal start;

    function _config()
        internal
        pure
        virtual
        returns (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        );

    function setUp() public {
        (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        ) = _config();
        list = new address[](places.length);
        for (uint256 index; index < places.length; index++) {
            // Fixed ascending addresses keep each token at its configured place.
            list[index] = address(uint160(0x30000 + index));
            deployCodeTo("IndexWorld.sol:IndexToken", abi.encode(places[index]), list[index]);
            IndexToken(list[index]).mint(address(this), amounts[index]);
        }
        pool = new IndexPool(
            "Index",
            "IDX",
            list,
            weights,
            1e13,
            address(0xFEE),
            address(0),
            0,
            false,
            address(this)
        );
        for (uint256 index; index < list.length; index++) {
            IndexToken(list[index]).approve(address(pool), FAR);
        }
        pool.start(amounts, shares, FAR);
        handler = new OutsiderHandler(pool);
        for (uint256 index; index < list.length; index++) {
            IndexToken(list[index]).mint(address(handler), FUNDS);
            start.push(FUNDS);
        }
        targetContract(address(handler));
    }

    function invariant_outsiderNeverEndsAhead() public {
        uint256 state = vm.snapshotState();
        uint256 shares = pool.balanceOf(address(handler));
        if (shares > 0) {
            vm.prank(address(handler));
            pool.exit(shares, new uint256[](list.length), new address[](0), FAR);
        }
        bool ahead;
        bool behind;
        for (uint256 index; index < list.length; index++) {
            uint256 held = IndexToken(list[index]).balanceOf(address(handler));
            if (held > start[index]) ahead = true;
            if (held < start[index]) behind = true;
        }
        vm.revertToState(state);
        if (ahead) assertTrue(behind, "ahead in a token, behind in none");
    }

    /// How much of each run the pool filled, so a run of refusals alone is visible.
    function afterInvariant() public view {
        console2.log(
            "filled", handler.filled(), "outsider shares", pool.balanceOf(address(handler))
        );
    }
}

contract IndexPoolOutsiderTwoInvariantTest is OutsiderInvariantBase {
    function _config()
        internal
        pure
        override
        returns (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        )
    {
        places = new uint8[](2);
        places[0] = 6;
        places[1] = 18;
        weights = new uint256[](2);
        weights[0] = 8e17;
        weights[1] = 2e17;
        amounts = new uint256[](2);
        amounts[0] = 1e6 * 1e6;
        amounts[1] = 1e6 * 1e18;
        shares = 1e24;
    }
}

contract IndexPoolOutsiderThreeInvariantTest is OutsiderInvariantBase {
    function _config()
        internal
        pure
        override
        returns (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        )
    {
        places = new uint8[](3);
        places[0] = 0;
        places[1] = 8;
        places[2] = 18;
        weights = new uint256[](3);
        weights[0] = 5e17;
        weights[1] = 3e17;
        weights[2] = 2e17;
        amounts = new uint256[](3);
        amounts[0] = 1e6;
        amounts[1] = 1e6 * 1e8;
        amounts[2] = 1e6 * 1e18;
        shares = 1e24;
    }
}

contract IndexPoolOutsiderEightInvariantTest is OutsiderInvariantBase {
    function _config()
        internal
        pure
        override
        returns (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        )
    {
        uint8[8] memory fixed_ = [6, 18, 8, 18, 0, 12, 18, 2];
        places = new uint8[](8);
        weights = new uint256[](8);
        amounts = new uint256[](8);
        for (uint256 index; index < 8; index++) {
            places[index] = fixed_[index];
            weights[index] = index == 0 ? 3e17 : 1e17;
            amounts[index] = 1e6 * 10 ** fixed_[index];
        }
        shares = 1e24;
    }
}

/// The exploit's ground: 0-, 2- and 6-decimal tokens started at a thousand raw units each,
/// the least a start allows, with the least shares.
contract IndexPoolOutsiderDustInvariantTest is OutsiderInvariantBase {
    function _config()
        internal
        pure
        override
        returns (
            uint8[] memory places,
            uint256[] memory weights,
            uint256[] memory amounts,
            uint256 shares
        )
    {
        places = new uint8[](3);
        places[0] = 0;
        places[1] = 2;
        places[2] = 6;
        weights = new uint256[](3);
        weights[0] = 4e17;
        weights[1] = 3e17;
        weights[2] = 3e17;
        amounts = new uint256[](3);
        amounts[0] = 1000;
        amounts[1] = 1000;
        amounts[2] = 1000;
        shares = 1e12;
    }
}
