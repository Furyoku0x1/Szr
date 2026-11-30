// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { Multicallable } from "solady/utils/Multicallable.sol";
import { ReentrancyGuard } from "solady/utils/ReentrancyGuard.sol";
import { IPoolManager } from "v4-core/interfaces/IPoolManager.sol";
import { IUnlockCallback } from "v4-core/interfaces/callback/IUnlockCallback.sol";
import { StateLibrary } from "v4-core/libraries/StateLibrary.sol";
import { PoolKey } from "v4-core/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "v4-core/types/PoolId.sol";
import { Currency } from "v4-core/types/Currency.sol";
import { BalanceDelta } from "v4-core/types/BalanceDelta.sol";
import { Liquidity } from "../Liquidity.sol";
import { SzrCore } from "../SzrCore.sol";

interface IWrapped {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @notice Shared base of the protocol's liquidity extensions: contracts that Liquidity's
/// manager funds with `sendFunding` and runs, to provide liquidity in pairs without SZR.
/// @dev Tokens leave only into pools (liquidity or swap input), to Core through `toCore`, and
/// into WETH by wrapping. No function pays an address the caller names. The manager is
/// trusted on prices and timing, as in Liquidity, but cannot take funds out. There are no
/// shares and no principal ledger: balances are the record, and every action emits an event.
abstract contract LiquidityExtension is ReentrancyGuard, Multicallable, IUnlockCallback {
    using StateLibrary for IPoolManager;
    using PoolIdLibrary for PoolKey;

    // Permit2 can spend any token that trusts it without an allowance, so it is never a hook.
    address internal constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    uint256 internal constant KIND_SWAP = 0;
    // Hook-owner calls that `hookCall` limits, so profit stays payable to this contract and
    // no arbitrage-hook market can be given away or taken over.
    bytes4 internal constant SET_RECIPIENT = bytes4(keccak256("setRecipient(uint256,address)"));
    bytes4 internal constant NOMINATE_OWNER =
        bytes4(keccak256("nominateOwner(uint256,address)"));
    bytes4 internal constant OPEN_MARKET = bytes4(keccak256("openMarket(address)"));
    bytes4 internal constant ACCEPT_OWNERSHIP = bytes4(keccak256("acceptOwnership(uint256)"));
    bytes4 internal constant TRANSFER_OWNER =
        bytes4(keccak256("transferOwner(uint256,address)"));

    struct SwapRequest {
        PoolKey key;
        bool zeroForOne;
        uint256 amount;
        uint256 minimumOut;
        uint160 sqrtPriceLimitX96;
        bytes hookData;
    }

    Liquidity public immutable liquidity;
    SzrCore public immutable core;
    IPoolManager public immutable poolManager;
    address public immutable szr;
    address public immutable weth;
    mapping(bytes32 poolId => bool registered) public routeRegistered;
    /// Tokens of a registered route or pool, which anyone may give through `donate`.
    mapping(address asset => bool) public donatable;
    /// Hooks the manager may send calls to through `hookCall`.
    mapping(address target => bool) public isHook;
    bytes32 internal expected;

    error ZeroAddress();
    error InvalidHook();
    error NotManager();
    error NotPoolManager();
    error UnexpectedCallback();
    error UnexpectedEther();
    error UnknownPool();
    error InvalidAsset();
    error InvalidDelta();
    error DeadlinePassed();
    error AboveMaximum();
    error BelowMinimum();
    error TransferAmountMismatch();
    error ForbiddenCall();
    error CallFailed();

    event RouteRegistered(bytes32 indexed poolId);
    event Swapped(bytes32 indexed poolId, bool zeroForOne, uint256 spent, uint256 received);
    event SentToCore(address indexed asset, uint256 amount);
    event Wrapped(uint256 amount);
    event Unwrapped(uint256 amount);
    event HookRegistered(address indexed target);
    event HookCalled(address indexed target, bytes4 indexed selector);
    event Donated(address indexed donor, address indexed asset, uint256 amount);

    constructor(Liquidity liquidity_) {
        if (address(liquidity_) == address(0)) revert ZeroAddress();
        liquidity = liquidity_;
        core = liquidity_.core();
        poolManager = liquidity_.poolManager();
        szr = liquidity_.token();
        weth = liquidity_.backingAsset();
    }

    modifier onlyManager() {
        if (msg.sender != liquidity.manager()) revert NotManager();
        _;
    }

    /// @dev Plain ETH is taken only from WETH (an unwrap), the pool manager (a take) and a
    /// registered hook, which may pay its earnings in ETH. A donor sends ETH through `donate`.
    receive() external payable virtual {
        if (msg.sender == weth) return;
        if (msg.sender == address(poolManager)) return;
        if (isHook[msg.sender]) return;
        revert UnexpectedEther();
    }

    /// @notice Marks an initialized v4 pool as one this contract may swap through.
    function registerRoute(PoolKey calldata pool) external nonReentrant onlyManager {
        PoolId poolId = pool.toId();
        (uint160 price,,,) = poolManager.getSlot0(poolId);
        if (price == 0) revert UnknownPool();
        routeRegistered[PoolId.unwrap(poolId)] = true;
        _allowDonations(Currency.unwrap(pool.currency0), Currency.unwrap(pool.currency1));
        emit RouteRegistered(PoolId.unwrap(poolId));
    }

    /// @notice Gives this contract tokens for its positions. It is a gift: the donor gets no
    /// shares and no claim, and the tokens leave only as any other balance does. Only WETH
    /// and the tokens of a registered route or pool are taken. ETH comes as `msg.value`, with
    /// `asset` zero, and stays ETH.
    function donate(address asset, uint256 amount) external payable nonReentrant {
        if (asset != weth) {
            if (!donatable[asset]) revert InvalidAsset();
        }
        if (asset == address(0)) {
            if (msg.value != amount) revert TransferAmountMismatch();
        } else {
            if (msg.value != 0) revert UnexpectedEther();
            uint256 beforeBalance = _balance(asset);
            SafeTransferLib.safeTransferFrom(asset, msg.sender, address(this), amount);
            // A token that takes a fee on transfer could not be used in a position either.
            if (_balance(asset) != beforeBalance + amount) revert TransferAmountMismatch();
        }
        emit Donated(msg.sender, asset, amount);
    }

    /// @notice One exact-input swap through a registered route, paid from this contract's
    /// balance. A swap through an arbitrage-hook pool carries the hook's own gas rule, so
    /// there is no gas check here.
    function swap(
        PoolKey calldata pool,
        bool zeroForOne,
        uint256 amountIn,
        uint256 minimumOut,
        uint160 sqrtPriceLimitX96,
        uint256 deadline,
        bytes calldata hookData
    ) external nonReentrant onlyManager returns (uint256 spent, uint256 received) {
        if (block.timestamp > deadline) revert DeadlinePassed();
        if (!routeRegistered[PoolId.unwrap(pool.toId())]) revert UnknownPool();
        if (amountIn > uint256(type(uint128).max)) revert AboveMaximum();
        bytes memory response = _unlock(
            KIND_SWAP,
            abi.encode(
                SwapRequest(pool, zeroForOne, amountIn, minimumOut, sqrtPriceLimitX96, hookData)
            )
        );
        (spent, received) = abi.decode(response, (uint256, uint256));
        emit Swapped(PoolId.unwrap(pool.toId()), zeroForOne, spent, received);
    }

    function wrap(uint256 amount) external nonReentrant onlyManager {
        IWrapped(weth).deposit{ value: amount }();
        emit Wrapped(amount);
    }

    function unwrap(uint256 amount) external nonReentrant onlyManager {
        IWrapped(weth).withdraw(amount);
        emit Unwrapped(amount);
    }

    /// @notice Gives WETH to Core as backing, or SZR to Core to retire. The approval is exact
    /// and reset to zero.
    function toCore(address asset, uint256 amount) external nonReentrant onlyManager {
        if (asset != weth) {
            if (asset != szr) revert InvalidAsset();
        }
        SafeTransferLib.safeApprove(asset, address(core), amount);
        if (asset == weth) core.donateBacking(amount);
        else core.donateSzr(amount);
        SafeTransferLib.safeApprove(asset, address(core), 0);
        emit SentToCore(asset, amount);
    }

    /// @notice Lets `hookCall` reach a contract. Only a contract that is not protected.
    function registerHook(address target) external nonReentrant onlyManager {
        if (target.code.length == 0) revert InvalidHook();
        if (_isProtected(target)) revert InvalidHook();
        isHook[target] = true;
        emit HookRegistered(target);
    }

    /// @notice Sends a registered hook any call, except those that move tokens or approvals
    /// and those that could give an arbitrage-hook market away or redirect its profit. The
    /// hook's own checks limit the rest. A revert inside the hook bubbles up.
    function hookCall(address target, bytes calldata data)
        external
        nonReentrant
        onlyManager
        returns (bytes memory result)
    {
        if (!isHook[target]) revert InvalidHook();
        // A registered address can become protected later, as the token of a new route.
        if (_isProtected(target)) revert InvalidHook();
        if (data.length < 4) revert ForbiddenCall();
        bytes4 pick = bytes4(data[:4]);
        _checkSelector(pick, data);
        bool ok;
        (ok, result) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
        emit HookCalled(target, pick);
    }

    /// @dev Addresses the manager must never reach with `hookCall` or register as a hook:
    /// everything this contract holds funds or rights in. Subclasses add their own.
    function _isProtected(address account) internal view virtual returns (bool) {
        if (account == address(0)) return true;
        if (account == address(this)) return true;
        if (account == weth) return true;
        if (account == szr) return true;
        if (account == address(core)) return true;
        if (account == address(liquidity)) return true;
        if (account == address(poolManager)) return true;
        if (account == PERMIT2) return true;
        if (donatable[account]) return true;
        return _looksLikeToken(account);
    }

    /// @dev True when `account` answers `balanceOf(this)` with a word, whatever the number.
    /// A token can be empty now and funded after the manager has set it up as a hook, so
    /// only a failed or short answer counts as "not a token".
    function _looksLikeToken(address account) internal view returns (bool) {
        (bool ok, bytes memory answer) =
            account.staticcall(abi.encodeWithSelector(0x70a08231, address(this)));
        if (!ok) return false;
        return answer.length >= 32;
    }

    function _checkSelector(bytes4 pick, bytes calldata data) internal view {
        if (_movesTokens(pick)) revert ForbiddenCall();
        if (pick == NOMINATE_OWNER) revert ForbiddenCall();
        if (pick == ACCEPT_OWNERSHIP) revert ForbiddenCall();
        if (pick == TRANSFER_OWNER) revert ForbiddenCall();
        if (pick == OPEN_MARKET) _requireSelf(data, 4);
        if (pick == SET_RECIPIENT) _requireSelf(data, 36);
    }

    /// @dev The address argument at `start` must be this contract, with clean upper bits.
    function _requireSelf(bytes calldata data, uint256 start) internal view {
        if (data.length < start + 32) revert ForbiddenCall();
        if (bytes32(data[start:start + 32]) != bytes32(uint256(uint160(address(this))))) {
            revert ForbiddenCall();
        }
    }

    function _movesTokens(bytes4 pick) internal pure returns (bool) {
        if (pick == 0xa9059cbb) return true; // transfer(address,uint256)
        if (pick == 0x23b872dd) return true; // transferFrom(address,address,uint256)
        if (pick == 0x095ea7b3) return true; // approve(address,uint256)
        if (pick == 0x39509351) return true; // increaseAllowance(address,uint256)
        if (pick == 0xd505accf) return true; // permit(...)
        if (pick == 0xa22cb465) return true; // setApprovalForAll(address,bool)
        if (pick == 0x42842e0e) return true; // safeTransferFrom(address,address,uint256)
        if (pick == 0xb88d4fde) return true; // safeTransferFrom(address,address,uint256,bytes)
        if (pick == 0xf242432a) return true; // 1155 safeTransferFrom(...)
        if (pick == 0x2eb2c2d6) return true; // safeBatchTransferFrom(...)
        if (pick == 0x095bcdb6) return true; // 6909 transfer(address,uint256,uint256)
        if (pick == 0xfe99049a) return true; // 6909 transferFrom(...)
        if (pick == 0x426a8493) return true; // 6909 approve(address,uint256,uint256)
        return pick == 0x558a7297; // setOperator(address,bool)
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        if (expected == bytes32(0)) revert UnexpectedCallback();
        if (keccak256(data) != expected) revert UnexpectedCallback();
        expected = bytes32(0);
        (uint256 kind, bytes memory payload) = abi.decode(data, (uint256, bytes));
        if (kind == KIND_SWAP) return _swapCallback(abi.decode(payload, (SwapRequest)));
        return _unlockAction(kind, payload);
    }

    /// @dev Subclasses add their own unlock actions here, under kinds above `KIND_SWAP`.
    function _unlockAction(uint256 kind, bytes memory payload)
        internal
        virtual
        returns (bytes memory);

    function _unlock(uint256 kind, bytes memory payload) internal returns (bytes memory) {
        bytes memory data = abi.encode(kind, payload);
        expected = keccak256(data);
        bytes memory response = poolManager.unlock(data);
        if (expected != bytes32(0)) revert UnexpectedCallback();
        return response;
    }

    function _swapCallback(SwapRequest memory request) internal returns (bytes memory) {
        BalanceDelta delta = poolManager.swap(
            request.key,
            IPoolManager.SwapParams({
                zeroForOne: request.zeroForOne,
                amountSpecified: -int256(request.amount),
                sqrtPriceLimitX96: request.sqrtPriceLimitX96
            }),
            request.hookData
        );
        int128 input = request.zeroForOne ? delta.amount0() : delta.amount1();
        int128 output = request.zeroForOne ? delta.amount1() : delta.amount0();
        if (input > 0) revert InvalidDelta();
        if (output < 0) revert InvalidDelta();
        uint256 spent = uint256(-int256(input));
        uint256 received = uint128(output);
        if (spent > request.amount) revert AboveMaximum();
        if (received < request.minimumOut) revert BelowMinimum();
        // A swap through an empty pool spends nothing and only moves its price.
        if (spent != 0) {
            _pay(request.zeroForOne ? request.key.currency0 : request.key.currency1, spent);
        }
        if (received != 0) {
            _take(request.zeroForOne ? request.key.currency1 : request.key.currency0, received);
        }
        return abi.encode(spent, received);
    }

    function _pay(Currency currency, uint256 amount) internal {
        address asset = Currency.unwrap(currency);
        if (asset == address(0)) {
            if (poolManager.settle{ value: amount }() != amount) {
                revert TransferAmountMismatch();
            }
            return;
        }
        poolManager.sync(currency);
        SafeTransferLib.safeTransfer(asset, address(poolManager), amount);
        if (poolManager.settle() != amount) revert TransferAmountMismatch();
    }

    function _take(Currency currency, uint256 amount) internal {
        address asset = Currency.unwrap(currency);
        uint256 beforeBalance = _balance(asset);
        poolManager.take(currency, address(this), amount);
        if (_balance(asset) != beforeBalance + amount) revert TransferAmountMismatch();
    }

    function _allowDonations(address one, address two) internal {
        donatable[one] = true;
        donatable[two] = true;
    }

    function _balance(address asset) internal view returns (uint256) {
        if (asset == address(0)) return address(this).balance;
        return SafeTransferLib.balanceOf(asset, address(this));
    }
}
