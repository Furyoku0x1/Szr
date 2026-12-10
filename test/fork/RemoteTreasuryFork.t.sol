// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { Test, Vm, console2 } from "forge-std/Test.sol";
import { Liquidity } from "../../src/Liquidity.sol";
import { SzrCore } from "../../src/SzrCore.sol";
import { SzrTreasury } from "../../src/SzrTreasury.sol";
import { HookAuthority } from "../../src/HookAuthority.sol";
import { IMetricFactory } from "../../src/interfaces/metric/IMetricFactory.sol";
import { ISzrLiquidity } from "../../src/interfaces/ISzrModules.sol";
import { AcrossAdapter } from "../../src/treasury/AcrossAdapter.sol";
import { RemoteTreasury } from "../../src/treasury/RemoteTreasury.sol";
import { ITreasuryPools } from "../../src/treasury/TreasuryPoolsRoutes.sol";
import { TreasuryRoutes } from "../../src/treasury/TreasuryRoutes.sol";
import { RemoteTreasuryMaker } from "../utils/RemoteWorld.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";

interface IWethLike {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/// @dev Across's `V3RelayData` as the live SpokePool takes it in `fillRelay`.
struct RelayData {
    bytes32 depositor;
    bytes32 recipient;
    bytes32 exclusiveRelayer;
    bytes32 inputToken;
    bytes32 outputToken;
    uint256 inputAmount;
    uint256 outputAmount;
    uint256 originChainId;
    uint256 depositId;
    uint32 fillDeadline;
    uint32 exclusivityDeadline;
    bytes message;
}

interface ISpokePoolFill {
    function fillRelay(
        RelayData calldata relayData,
        uint256 repaymentChainId,
        bytes32 repayment
    ) external;
}

/// @dev Origin side (docs/specs/remote-treasury.md): a remote treasury on Base, with a
/// `HookAuthority`, bridges WETH to Robinhood through the live Across SpokePool. Runs only
/// with a `BASE_RPC_URL`:
///     BASE_RPC_URL=https://mainnet.base.org \
///         forge test --match-contract RemoteTreasuryBaseForkTest -vv
contract RemoteTreasuryBaseForkTest is Test {
    address internal constant POOL_MANAGER = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;
    address internal constant SPOKE = 0x09aea4b2242abC8bb4BB78D537A67a245A7bEC64;
    address internal constant ROBINHOOD_WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant HOME = address(0x5A2e);
    bytes32 internal constant FUNDS_DEPOSITED = keccak256(
        "FundsDeposited(bytes32,bytes32,uint256,uint256,uint256,uint256,uint32,uint32,uint32,"
        "bytes32,bytes32,bytes32,bytes)"
    );

    function test_theTreasuryBridgesWethThroughTheLiveSpokePool() public {
        string memory url = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        HookAuthority authority = new HookAuthority(POOL_MANAGER, WETH, address(this));
        ISzrLiquidity auth = ISzrLiquidity(address(authority));
        RemoteTreasuryMaker maker =
            RemoteTreasuryMaker(deployCode("RemoteWorld.sol:RemoteTreasuryMaker"));
        address[] memory none = new address[](0);
        address predicted = vm.computeCreateAddress(address(maker), vm.getNonce(address(maker)));
        address aux =
            deployCode("IndexPoolsAux.sol:IndexPoolsAux", abi.encode(auth, predicted, none));
        address madePools = deployCode(
            "IndexPools.sol:IndexPools", abi.encode(auth, predicted, aux, none, none)
        );
        RemoteTreasury treasury = maker.make(
            auth,
            IPoolManager(POOL_MANAGER),
            WETH,
            IMetricFactory(address(0)),
            ITreasuryPools(madePools),
            HOME,
            4663
        );
        AcrossAdapter adapter = new AcrossAdapter(SPOKE);
        treasury.setAdapter(address(adapter), true);
        IWethLike(WETH).deposit{ value: 1e18 }();
        // A transfer stands in for what the index pools and the hook send.
        IWethLike(WETH).transfer(address(treasury), 1e18);
        bytes memory data = abi.encode(
            ROBINHOOD_WETH,
            uint256(0.98e18),
            uint32(block.timestamp - 60),
            uint32(block.timestamp + 3 hours)
        );
        vm.recordLogs();
        treasury.bridge(address(adapter), WETH, 1e18, 0, data, block.timestamp);
        _assertDeposit(vm.getRecordedLogs(), address(treasury));
        assertEq(IWethLike(WETH).balanceOf(address(treasury)), 0, "all of it left");
        assertEq(IWethLike(WETH).balanceOf(address(adapter)), 0, "the adapter keeps nothing");
    }

    function _assertDeposit(Vm.Log[] memory logs, address treasury) internal view {
        bool seen;
        for (uint256 index; index < logs.length; index++) {
            if (logs[index].emitter != SPOKE) continue;
            if (logs[index].topics[0] != FUNDS_DEPOSITED) continue;
            seen = true;
            assertEq(uint256(logs[index].topics[1]), 4663, "destination chain");
            assertEq(logs[index].topics[3], bytes32(uint256(uint160(treasury))), "depositor");
            (
                bytes32 input,
                bytes32 output,
                uint256 inAmount,
                uint256 outAmount,,,,
                bytes32 to,,
            ) = abi.decode(
                logs[index].data,
                (
                    bytes32,
                    bytes32,
                    uint256,
                    uint256,
                    uint32,
                    uint32,
                    uint32,
                    bytes32,
                    bytes32,
                    bytes
                )
            );
            assertEq(input, bytes32(uint256(uint160(WETH))));
            assertEq(output, bytes32(uint256(uint160(ROBINHOOD_WETH))));
            assertEq(inAmount, 1e18);
            assertEq(outAmount, 0.98e18);
            assertEq(to, bytes32(uint256(uint160(HOME))), "the home treasury");
        }
        assertTrue(seen, "the SpokePool recorded the deposit");
    }
}

/// @dev Arrival side, required before any adapter delivers WETH to a contract: on a Robinhood
/// fork, a relayer fills a deposit whose recipient is `SzrTreasury` and whose output token is
/// WETH, and the treasury then `back`s what arrived. Runs only with a `FORK_RPC_URL`:
///     FORK_RPC_URL=https://rpc.mainnet.chain.robinhood.com \
///         forge test --match-contract RemoteTreasuryArrivalForkTest -vv
contract RemoteTreasuryArrivalForkTest is Test {
    Liquidity internal constant LIQUIDITY =
        Liquidity(0x8c1261C469E83E93aa19Af8f07FD939078Dd1344);
    address internal constant METRIC_FACTORY = 0x2a53833cc95548cf52c7b159110e22D3a9018f32;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant SPOKE = 0xD29C85F15DF544bA632C9E25829fd29d767d7978;
    uint256 internal constant FAR = type(uint256).max;

    function _empty() internal pure returns (TreasuryRoutes.Hop[] memory) {
        return new TreasuryRoutes.Hop[](0);
    }

    function test_aFillToTheSzrTreasuryArrivesAndBacks() public {
        string memory url = vm.envOr("FORK_RPC_URL", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        SzrCore core = SzrCore(LIQUIDITY.core());
        SzrTreasury treasury =
            new SzrTreasury(core, LIQUIDITY.poolManager(), IMetricFactory(METRIC_FACTORY));
        address relayer = address(0xBEEF);
        uint256 amount = 1e18;
        vm.deal(relayer, 2e18);
        vm.startPrank(relayer);
        IWethLike(WETH).deposit{ value: 2e18 }();
        IWethLike(WETH).approve(SPOKE, type(uint256).max);
        RelayData memory relay = RelayData({
            depositor: bytes32(uint256(0xD3)),
            recipient: bytes32(uint256(uint160(address(treasury)))),
            exclusiveRelayer: bytes32(0),
            inputToken: bytes32(uint256(uint160(0x4200000000000000000000000000000000000006))),
            outputToken: bytes32(uint256(uint160(WETH))),
            inputAmount: amount,
            outputAmount: amount,
            originChainId: 8453,
            depositId: 1,
            fillDeadline: uint32(block.timestamp + 1 hours),
            exclusivityDeadline: 0,
            message: ""
        });
        ISpokePoolFill(SPOKE).fillRelay(relay, 8453, bytes32(uint256(uint160(relayer))));
        vm.stopPrank();
        uint256 wethHeld = IWethLike(WETH).balanceOf(address(treasury));
        uint256 ethHeld = address(treasury).balance;
        console2.log("WETH that arrived", wethHeld);
        console2.log("ETH that arrived", ethHeld);
        assertEq(wethHeld + ethHeld, amount, "the whole fill arrived, in one form or the other");
        // Whatever form it took, `wrapEther` makes it WETH and `back` takes all of it.
        if (ethHeld != 0) treasury.wrapEther();
        assertEq(IWethLike(WETH).balanceOf(address(treasury)), amount);
        uint256 reserve = core.reserveCash();
        vm.prank(LIQUIDITY.manager());
        (uint256 backed, uint256 fee) = treasury.back(WETH, amount, _empty(), amount, FAR);
        assertEq(backed + fee, amount);
        assertEq(core.reserveCash(), reserve + backed, "Core's reserves rose");
        assertEq(IWethLike(WETH).balanceOf(address(treasury)), 0);
    }
}
