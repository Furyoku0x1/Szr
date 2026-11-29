// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { console2 } from "forge-std/console2.sol";
import { Vm } from "forge-std/Vm.sol";
import { ArbitrageLogic } from "../../src/arbitrage/ArbitrageLogic.sol";
import { LibString } from "solady/utils/LibString.sol";

/// What a run of worlds adds up to. A P1b violation is counted once, under E7 if the world
/// used every round, else E1 or E2 if the generator tagged it, else untagged.
struct Totals {
    uint256 ran;
    uint256 valid;
    uint256 multi;
    uint256 many;
    uint256 outside;
    uint256 outsideMany;
    uint256 edge;
    uint256 costly;
    uint256 layered;
    uint256 ethHome;
    uint256 twoTokens;
    uint256 costlyOver;
    uint256 costlyCost;
    uint256 p2Tagged;
    uint256 denseWorlds;
    uint256 e7Worlds;
    uint256 p1a;
    uint256 p2;
    uint256 p1bUntagged;
    uint256 p1bE1;
    uint256 p1bE2;
    uint256 p1bE7;
    uint256 e8Worlds;
    uint256 p1bE8;
    uint256 gasUsed;
    int256 worst;
    uint256[5] skipped;
}

/// @dev The differential fuzzer's report, kept in a library so that its strings are not part
/// of the test contract's own code, which sits near the size limit.
library ArbitrageFuzzLog {
    function p1a(uint256 low) external pure returns (string memory) {
        return string.concat(
            "P1a: the first cycle differs at the lowest gas ", LibString.toString(low), ". "
        );
    }

    /// The sum of the profits of the `Arbitraged` events in `logs`.
    function arbitragedProfit(Vm.Log[] memory logs) external pure returns (uint256 left) {
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].topics[0] != ArbitrageLogic.Arbitraged.selector) continue;
            (, uint256 gained) = abi.decode(logs[index].data, (bool, uint256));
            left += gained;
        }
    }

    function p1c(uint256 left, uint256 control, uint256 minimum, uint256 low)
        external
        pure
        returns (string memory)
    {
        return string.concat(
            "P1c: an arb after the swap at gas ",
            LibString.toString(low),
            " finds ",
            LibString.toString(left),
            " against ",
            LibString.toString(control),
            " at full gas, a minimum of ",
            LibString.toString(minimum),
            ". "
        );
    }

    /// `rounds` are the cycles before the swap at full and at the lowest gas, then after it.
    function p1b(int256 gain, uint256 minimum, uint256 low, uint256[4] memory rounds)
        external
        pure
        returns (string memory)
    {
        return string.concat(
            "P1b: the swapper keeps ",
            LibString.toString(gain),
            " against a minimum of ",
            LibString.toString(minimum),
            " at gas ",
            LibString.toString(low),
            "; cycles before the swap: ",
            LibString.toString(rounds[0]),
            " at full gas, ",
            LibString.toString(rounds[1]),
            " at the lowest; after it: ",
            LibString.toString(rounds[2]),
            " and ",
            LibString.toString(rounds[3]),
            ". "
        );
    }

    function band(uint256 first, uint256 last, uint256 count, uint256 cost)
        external
        pure
        returns (string memory)
    {
        return string.concat(
            "P2: fails from ",
            LibString.toString(first),
            " to ",
            LibString.toString(last),
            " (",
            LibString.toString(count),
            " levels); the swap alone costs ",
            LibString.toString(cost),
            ". "
        );
    }

    function replay(uint256 seed, bool adv, bool real, string memory mode)
        external
        pure
        returns (string memory)
    {
        return string.concat(
            "\nREPLAY (paste into ",
            mode,
            "):\n    function testReplay",
            LibString.toString(seed),
            "() public { _replay(",
            LibString.toString(seed),
            ", ",
            adv ? "true" : "false",
            ", ",
            real ? "true" : "false",
            "); }\n"
        );
    }

    function violation(
        bool real,
        bool adv,
        uint256 seed,
        string memory tags,
        bool e7,
        string memory text
    ) external pure {
        console2.log(real ? "REALISTIC" : "STRESS", adv ? "ADVERSARIAL" : "WELL-FUNDED");
        console2.log("seed", seed, "tags:", tags);
        console2.log(e7 ? "E7 (all rounds used)" : "not E7");
        console2.log(text);
    }

    function print(Totals memory totals, bool adv, bool real, uint256 worlds) external pure {
        console2.log(real ? "REALISTIC" : "STRESS", adv ? "adversarial" : "well-funded");
        console2.log("  worlds asked for", worlds, "run", totals.ran);
        console2.log("  not run (memory or gas guard)", worlds - totals.ran);
        console2.log("  worlds valid", totals.valid, "unbuildable", totals.skipped[1]);
        console2.log("  no input", totals.skipped[2], "fails at full gas", totals.skipped[3]);
        console2.log("  skipped for the call's gas", totals.skipped[4]);
        console2.log("  swaps in connecting or two-token pools", totals.multi);
        console2.log("  worlds that made a searchMany", totals.many);
        console2.log(
            "  outside-market worlds", totals.outside, "of them searchMany", totals.outsideMany
        );
        console2.log("  worlds with the dense sweep", totals.denseWorlds);
        console2.log(
            "  shapes: edge / costly / layered", totals.edge, totals.costly, totals.layered
        );
        console2.log("  shapes: eth-home / two-token", totals.ethHome, totals.twoTokens);
        console2.log(
            "  costly worlds over SWAP_GAS",
            totals.costlyOver,
            "total own cost",
            totals.costlyCost
        );
        console2.log("  P2 tagged SWAPCOST", totals.p2Tagged);
        console2.log("  worlds that used every round (E7)", totals.e7Worlds);
        console2.log("  P1a", totals.p1a, "P2", totals.p2);
        console2.log(
            "  worlds with three covered units at the lowest gas (E8)", totals.e8Worlds
        );
        console2.log("  P1b untagged", totals.p1bUntagged, "E7", totals.p1bE7);
        console2.log("  P1b E8", totals.p1bE8);
        console2.log("  P1b E1", totals.p1bE1, "E2", totals.p1bE2);
        console2.log("  gas per world (EVM)", totals.gasUsed / (totals.ran + 1));
        console2.log(
            "  worst gain from less gas, in profit-token wei",
            uint256(totals.worst < 0 ? int256(0) : totals.worst)
        );
    }
}
