// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { MetricExtensionWorld } from "./MetricLiquidityExtension.t.sol";
import { LiquidityExtension } from "../src/extensions/LiquidityExtension.sol";
import { MetricSwapping } from "../src/extensions/MetricSwapping.sol";
import { IHooks } from "v4-core/interfaces/IHooks.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { BalanceDelta, BalanceDeltaLibrary } from "v4-core/types/BalanceDelta.sol";
import { BeforeSwapDelta, BeforeSwapDeltaLibrary } from "v4-core/types/BeforeSwapDelta.sol";
import { StdStorage, stdStorage } from "forge-std/StdStorage.sol";
import { TestAsset } from "./utils/TestAsset.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { Currency } from "v4-core/types/Currency.sol";

/// @dev A foreign hook with every liquidity and swap callback and no return delta. It
/// records the `hookData` each callback receives, and has a few owner-style functions for
/// `hookCall`.
contract RecordingHook {
    error Boom(uint256 code);

    mapping(bytes4 selector => bytes data) public last;
    mapping(bytes4 selector => uint256 count) public count;
    uint256 public pinged;

    receive() external payable { }

    function ping(uint256 value) external returns (uint256) {
        pinged = value;
        return value + 1;
    }

    function fail() external pure {
        revert Boom(7);
    }

    function pay(address to, uint256 amount) external {
        (bool ok,) = to.call{ value: amount }("");
        require(ok, "pay failed");
    }

    function openMarket(address) external pure returns (uint256) {
        return 1;
    }

    function setRecipient(uint256, address) external pure { }

    function _note(bytes4 selector, bytes calldata data) internal {
        last[selector] = data;
        count[selector]++;
    }

    function beforeAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata data
    ) external returns (bytes4) {
        _note(this.beforeAddLiquidity.selector, data);
        return this.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata data
    ) external returns (bytes4, BalanceDelta) {
        _note(this.afterAddLiquidity.selector, data);
        return (this.afterAddLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata data
    ) external returns (bytes4) {
        _note(this.beforeRemoveLiquidity.selector, data);
        return this.beforeRemoveLiquidity.selector;
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata data
    ) external returns (bytes4, BalanceDelta) {
        _note(this.afterRemoveLiquidity.selector, data);
        return (this.afterRemoveLiquidity.selector, BalanceDeltaLibrary.ZERO_DELTA);
    }

    function beforeSwap(
        address,
        PoolKey calldata,
        IPoolManager.SwapParams calldata,
        bytes calldata data
    ) external returns (bytes4, BeforeSwapDelta, uint24) {
        _note(this.beforeSwap.selector, data);
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function afterSwap(
        address,
        PoolKey calldata,
        IPoolManager.SwapParams calldata,
        BalanceDelta,
        bytes calldata data
    ) external returns (bytes4, int128) {
        _note(this.afterSwap.selector, data);
        return (this.afterSwap.selector, 0);
    }
}

/// @dev Extensions on any hook (`docs/specs/extension-any-hook.md`): positions and swaps
/// behind a foreign hook that sees the manager's `hookData`, the return-delta refusal, and
/// the registration and calls of hooks.
/// @dev An ERC-1363 style token: `approveAndCall` approves the spender on the caller's behalf.
contract Token1363 is TestAsset {
    function approveAndCall(address spender, uint256 value) external returns (bool) {
        _approve(msg.sender, spender, value);
        return true;
    }
}

contract LiquidityExtensionHooksTest is MetricExtensionWorld {
    using stdStorage for StdStorage;

    // Before and after add, remove and swap: bits 11 to 6.
    address internal constant FOREIGN = address(uint160(0xA0 << 152 | 0xFC0));
    // After add with its return delta, and after remove with its return delta.
    address internal constant ADD_DELTA = address(uint160(0xA1 << 152 | 1 << 10 | 1 << 1));
    address internal constant REMOVE_DELTA = address(uint160(0xA2 << 152 | 1 << 8 | 1));

    RecordingHook internal rec;

    function setUp() public override {
        super.setUp();
        deployCodeTo("LiquidityExtensionHooks.t.sol:RecordingHook", FOREIGN);
        rec = RecordingHook(payable(FOREIGN));
    }

    function _foreignPool() internal returns (PoolKey memory pool) {
        pool = _pair(address(backing), address(coin), 3_000, FOREIGN);
        manager.initialize(pool, uint160(1 << 96));
        _provide(pool, HELD);
        ext.registerRoute(pool);
    }

    function _seen(bytes4 selector) internal view returns (bytes memory) {
        return rec.last(selector);
    }

    // ---------------------------------------------------------------------------------
    // Positions and swaps behind a foreign hook
    // ---------------------------------------------------------------------------------

    function testPositionsOnAForeignHookPassTheManagersHookData() public {
        PoolKey memory pool = _foreignPool();
        uint256 pid = ext.addPosition(pool, -600, 600);
        ext.deploy(pid, 10_000e18, MAX, MAX, block.timestamp, hex"d0d0");
        assertEq(_seen(IHooks.beforeAddLiquidity.selector), hex"d0d0", "before add");
        assertEq(_seen(IHooks.afterAddLiquidity.selector), hex"d0d0", "after add");
        ext.collect(pid, hex"c0c0");
        assertEq(_seen(IHooks.beforeRemoveLiquidity.selector), hex"c0c0", "collect, before");
        assertEq(_seen(IHooks.afterRemoveLiquidity.selector), hex"c0c0", "collect, after");
        ext.withdraw(pid, 10_000e18, 0, 0, block.timestamp, hex"b1b1");
        assertEq(_seen(IHooks.beforeRemoveLiquidity.selector), hex"b1b1", "withdraw, before");
        assertEq(_seen(IHooks.afterRemoveLiquidity.selector), hex"b1b1", "withdraw, after");
    }

    function testASwapThroughAForeignHookPassesTheManagersHookData() public {
        PoolKey memory pool = _foreignPool();
        bool zeroForOne = Currency.unwrap(pool.currency0) == address(backing);
        ext.swap(
            pool, zeroForOne, 1e18, 0, zeroForOne ? FLOOR : CEILING, block.timestamp, hex"5a5a"
        );
        assertEq(_seen(IHooks.beforeSwap.selector), hex"5a5a", "before swap");
        assertEq(_seen(IHooks.afterSwap.selector), hex"5a5a", "after swap");
    }

    function testAddPositionRefusesBothReturnDeltaFlags() public {
        address[2] memory hooks = [ADD_DELTA, REMOVE_DELTA];
        for (uint256 index; index < hooks.length; index++) {
            PoolKey memory pool = _pair(address(backing), address(coin), 3_000, hooks[index]);
            manager.initialize(pool, uint160(1 << 96));
            ext.registerRoute(pool);
            vm.expectRevert(MetricSwapping.InvalidPool.selector);
            ext.addPosition(pool, -600, 600);
        }
    }

    // ---------------------------------------------------------------------------------
    // registerHook
    // ---------------------------------------------------------------------------------

    function testRegisterHookIsManagerOnlyAndNeedsCode() public {
        vm.prank(alice);
        vm.expectRevert(LiquidityExtension.NotManager.selector);
        ext.registerHook(address(rec));
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(makeAddr("nobody"));
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(address(0));
        assertFalse(ext.isHook(address(rec)));
        vm.expectEmit(true, false, false, false, address(ext));
        emit LiquidityExtension.HookRegistered(address(rec));
        ext.registerHook(address(rec));
        assertTrue(ext.isHook(address(rec)));
    }

    function testRegisterHookRefusesEveryProtectedClassOfTheV4Extension() public {
        // WETH is not a token of this route, so only its own rule refuses it.
        _route(_openPool(address(coin), address(usd), 3_000));
        address unadded = address(_pool(address(t0), address(t1), none));
        address[10] memory refused = [
            address(backing),
            address(szr),
            address(coin),
            address(core),
            address(locker),
            address(manager),
            address(ext),
            address(metricFactory),
            address(pool),
            unadded
        ];
        for (uint256 index; index < refused.length; index++) {
            vm.expectRevert(LiquidityExtension.InvalidHook.selector);
            ext.registerHook(refused[index]);
        }
    }

    function testRegisterHookRefusesEveryProtectedClassOfTheMetricExtension() public {
        address unadded = address(_pool(address(t0), address(t1), none));
        address[10] memory refused = [
            address(backing),
            address(szr),
            address(coin),
            address(core),
            address(locker),
            address(manager),
            address(mext),
            address(metricFactory),
            address(pool),
            unadded
        ];
        for (uint256 index; index < refused.length; index++) {
            vm.expectRevert(LiquidityExtension.InvalidHook.selector);
            mext.registerHook(refused[index]);
        }
    }

    // ---------------------------------------------------------------------------------
    // hookCall
    // ---------------------------------------------------------------------------------

    function _registered() internal {
        ext.registerHook(address(rec));
    }

    function testHookCallIsManagerOnlyAndNeedsARegisteredHook() public {
        bytes memory data = abi.encodeCall(rec.ping, (5));
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.hookCall(address(rec), data);
        _registered();
        vm.prank(alice);
        vm.expectRevert(LiquidityExtension.NotManager.selector);
        ext.hookCall(address(rec), data);
        vm.expectEmit(true, true, false, false, address(ext));
        emit LiquidityExtension.HookCalled(address(rec), rec.ping.selector);
        bytes memory result = ext.hookCall(address(rec), data);
        assertEq(abi.decode(result, (uint256)), 6, "the result comes back");
        assertEq(rec.pinged(), 5, "the hook ran");
    }

    /// A registered address that later becomes a token of a route is out of reach.
    function testHookCallRefusesATargetThatBecameProtected() public {
        _registered();
        ext.hookCall(address(rec), abi.encodeCall(rec.ping, (1)));
        bool first = address(rec) < address(coin);
        PoolKey memory odd = PoolKey(
            Currency.wrap(first ? address(rec) : address(coin)),
            Currency.wrap(first ? address(coin) : address(rec)),
            3_000,
            60,
            IHooks(address(0))
        );
        manager.initialize(odd, uint160(1 << 96));
        ext.registerRoute(odd);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.hookCall(address(rec), abi.encodeCall(rec.ping, (2)));
        assertEq(rec.pinged(), 1, "not called again");
    }

    function testHookCallRefusesShortData() public {
        _registered();
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), "");
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), hex"a9059c");
    }

    function testHookCallRefusesEveryTokenMovingSelector() public {
        _registered();
        bytes4[16] memory refused = [
            bytes4(0xa9059cbb), // transfer(address,uint256)
            0x23b872dd, // transferFrom(address,address,uint256)
            0x095ea7b3, // approve(address,uint256)
            0x39509351, // increaseAllowance(address,uint256)
            0xd505accf, // permit(address,address,uint256,uint256,uint8,bytes32,bytes32)
            0xa22cb465, // setApprovalForAll(address,bool)
            0x42842e0e, // safeTransferFrom(address,address,uint256)
            0xb88d4fde, // safeTransferFrom(address,address,uint256,bytes)
            0xf242432a, // safeTransferFrom(address,address,uint256,uint256,bytes)
            0x2eb2c2d6, // safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)
            0x095bcdb6, // transfer(address,uint256,uint256)
            0xfe99049a, // transferFrom(address,address,uint256,uint256)
            0x426a8493, // approve(address,uint256,uint256)
            0x558a7297, // setOperator(address,bool)
            bytes4(keccak256("nominateOwner(uint256,address)")),
            bytes4(keccak256("acceptOwnership(uint256)"))
        ];
        for (uint256 index; index < refused.length; index++) {
            vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
            ext.hookCall(address(rec), abi.encodePacked(refused[index], new bytes(160)));
        }
    }

    function testTheSelectorTableMatchesTheSignatures() public pure {
        assertEq(bytes4(0xa9059cbb), bytes4(keccak256("transfer(address,uint256)")));
        assertEq(bytes4(0x23b872dd), bytes4(keccak256("transferFrom(address,address,uint256)")));
        assertEq(bytes4(0x095ea7b3), bytes4(keccak256("approve(address,uint256)")));
        assertEq(bytes4(0x39509351), bytes4(keccak256("increaseAllowance(address,uint256)")));
        assertEq(
            bytes4(0xd505accf),
            bytes4(keccak256("permit(address,address,uint256,uint256,uint8,bytes32,bytes32)"))
        );
        assertEq(bytes4(0xa22cb465), bytes4(keccak256("setApprovalForAll(address,bool)")));
        assertEq(
            bytes4(0x42842e0e), bytes4(keccak256("safeTransferFrom(address,address,uint256)"))
        );
        assertEq(
            bytes4(0xb88d4fde),
            bytes4(keccak256("safeTransferFrom(address,address,uint256,bytes)"))
        );
        assertEq(
            bytes4(0xf242432a),
            bytes4(keccak256("safeTransferFrom(address,address,uint256,uint256,bytes)"))
        );
        assertEq(
            bytes4(0x2eb2c2d6),
            bytes4(
                keccak256("safeBatchTransferFrom(address,address,uint256[],uint256[],bytes)")
            )
        );
        assertEq(bytes4(0x095bcdb6), bytes4(keccak256("transfer(address,uint256,uint256)")));
        assertEq(
            bytes4(0xfe99049a),
            bytes4(keccak256("transferFrom(address,address,uint256,uint256)"))
        );
        assertEq(bytes4(0x426a8493), bytes4(keccak256("approve(address,uint256,uint256)")));
        assertEq(bytes4(0x558a7297), bytes4(keccak256("setOperator(address,bool)")));
    }

    function testOpenMarketAndSetRecipientNeedTheExtensionAsTheArgument() public {
        _registered();
        address self = address(ext);
        ext.hookCall(address(rec), abi.encodeCall(rec.openMarket, (self)));
        ext.hookCall(address(rec), abi.encodeCall(rec.setRecipient, (3, self)));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodeCall(rec.openMarket, (alice)));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodeCall(rec.setRecipient, (3, alice)));
        // Dirty upper bits are not the extension, and neither is a call too short to say.
        bytes32 dirty = bytes32(uint256(uint160(self)) | (1 << 200));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodePacked(rec.openMarket.selector, dirty));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(
            address(rec), abi.encodePacked(rec.setRecipient.selector, uint256(3), dirty)
        );
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodePacked(rec.openMarket.selector));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodePacked(rec.setRecipient.selector, uint256(3)));
    }

    function testHookRevertsBubbleUpUnchanged() public {
        _registered();
        vm.expectRevert(abi.encodeWithSelector(RecordingHook.Boom.selector, 7));
        ext.hookCall(address(rec), abi.encodeCall(rec.fail, ()));
    }

    // ---------------------------------------------------------------------------------
    // receive
    // ---------------------------------------------------------------------------------

    function testEtherComesFromARegisteredHookOnly() public {
        vm.deal(address(rec), 3 ether);
        // Not registered yet: the hook's payment bounces.
        bytes memory pay = abi.encodeCall(rec.pay, (address(ext), 1 ether));
        vm.expectRevert("pay failed");
        rec.pay(address(ext), 1 ether);
        _registered();
        uint256 before = address(ext).balance;
        ext.hookCall(address(rec), pay);
        assertEq(address(ext).balance, before + 1 ether, "a registered hook pays ETH");
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(ext).call{ value: 1 }("");
        assertFalse(ok, "a stranger's ETH is refused");
        // The Metric extension has its own registry.
        vm.expectRevert("pay failed");
        rec.pay(address(mext), 1 ether);
        mext.registerHook(address(rec));
        mext.hookCall(address(rec), abi.encodeCall(rec.pay, (address(mext), 1 ether)));
        assertEq(address(mext).balance, 1 ether);
    }

    // ---------------------------------------------------------------------------------
    // Permit2 and held balances
    // ---------------------------------------------------------------------------------

    function testPermit2IsNeverAHook() public {
        address permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
        vm.etch(permit2, address(rec).code);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(permit2);
    }

    function testATokenSentStraightToTheExtensionIsRefused() public {
        TestAsset stray = new TestAsset();
        stray.mint(address(ext), 1);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(address(stray));
    }

    /// A token that is empty today is still refused: it could be set up now and funded later.
    function testAZeroBalanceTokenIsRefused() public {
        TestAsset empty = new TestAsset();
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(address(empty));
    }

    /// ERC-1363 `approveAndCall` approves the caller's own address, so it is no token mover
    /// by selector. The guard must refuse the token before any balance exists.
    function testAnErc1363TokenAtZeroBalanceIsRefusedAtRegisterAndAtCall() public {
        Token1363 token = new Token1363();
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.registerHook(address(token));
        _forceHook(address(token));
        bytes memory data =
            abi.encodeCall(token.approveAndCall, (address(this), type(uint256).max));
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.hookCall(address(token), data);
        assertEq(token.allowance(address(ext), address(this)), 0, "no approval was given");
    }

    function testPermit2IsRefusedAtCallTime() public {
        address permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
        vm.etch(permit2, address(rec).code);
        _forceHook(permit2);
        vm.expectRevert(LiquidityExtension.InvalidHook.selector);
        ext.hookCall(permit2, abi.encodeCall(rec.ping, (1)));
    }

    /// What the Permit2 guard prevents: Solady tokens give Permit2 an unlimited allowance, so
    /// Permit2 can pull a held balance with no approval from the extension.
    function testPermit2CanPullASoladyTokenWithNoApproval() public {
        TestAsset held = new TestAsset();
        held.mint(address(ext), 5);
        address permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
        assertEq(held.allowance(address(ext), permit2), type(uint256).max);
        vm.prank(permit2);
        held.transferFrom(address(ext), address(this), 5);
        assertEq(held.balanceOf(address(this)), 5);
    }

    function testAnAnswerWithoutABalanceIsNotOne() public {
        // A hook has no `balanceOf`, so the staticcall fails and it stays usable.
        ext.registerHook(address(rec));
        ext.hookCall(address(rec), abi.encodeCall(rec.ping, (9)));
        assertEq(rec.pinged(), 9);
    }

    /// An answer shorter than a word is not a token's, so it neither blocks nor reverts.
    function testAShortAnswerIsNotAToken() public {
        address odd = makeAddr("short");
        vm.etch(odd, hex"60016000f3");
        ext.registerHook(odd);
        assertTrue(ext.isHook(odd));
    }

    /// A call that reverts on `balanceOf` is not a token's either.
    function testARevertingBalanceOfIsNotAToken() public {
        address odd = makeAddr("reverting");
        vm.etch(odd, hex"60006000fd");
        ext.registerHook(odd);
        assertTrue(ext.isHook(odd));
    }

    function testTransferOwnerIsRefused() public {
        _registered();
        assertEq(bytes4(0x1ebe85ba), bytes4(keccak256("transferOwner(uint256,address)")));
        vm.expectRevert(LiquidityExtension.ForbiddenCall.selector);
        ext.hookCall(address(rec), abi.encodeWithSelector(0x1ebe85ba, 1, address(this)));
    }

    /// Sets `isHook` as if the address had been registered before it was what it is.
    function _forceHook(address target) internal {
        stdstore.target(address(ext))
            .sig("isHook(address)")
            .with_key(target)
            .checked_write(true);
    }
}
