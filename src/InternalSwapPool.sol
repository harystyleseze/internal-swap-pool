// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;
 
import {SwapMath} from '@uniswap/v4-core/src/libraries/SwapMath.sol';
import {Hooks, IHooks} from '@uniswap/v4-core/src/libraries/Hooks.sol';
import {BalanceDelta} from '@uniswap/v4-core/src/types/BalanceDelta.sol';
import {Currency, CurrencyLibrary} from '@uniswap/v4-core/src/types/Currency.sol';
import {PoolId, PoolIdLibrary} from '@uniswap/v4-core/src/types/PoolId.sol';
import {PoolKey} from '@uniswap/v4-core/src/types/PoolKey.sol';
import {BeforeSwapDelta, toBeforeSwapDelta} from '@uniswap/v4-core/src/types/BeforeSwapDelta.sol';
import {ModifyLiquidityParams, SwapParams} from '@uniswap/v4-core/src/types/PoolOperation.sol';
import {StateLibrary} from '@uniswap/v4-core/src/libraries/StateLibrary.sol';
import {CurrencySettler} from '@uniswap/v4-core/test/utils/CurrencySettler.sol';
 
import {IERC20Minimal} from '@uniswap/v4-core/src/interfaces/external/IERC20Minimal.sol';
import {IPoolManager} from '@uniswap/v4-core/src/interfaces/IPoolManager.sol';
 
/**
 * This contract sets up our Uniswap V4 integration, allowing for hook logic to be applied
 * to our pools. This also implements pool fee management and LP reward distribution through
 * the `donate` logic.
 *
 * When fees are collected they will be distributed between the Uniswap V4 pool that was
 * interacted with, to promote liquidity, and an optional beneficiary.
 *
 * The calculation of the fees paid into the {FeeCollector} should be undertaken by the
 * individual contracts that are calling it.
 */
contract InternalSwapPool is IHooks {

    error HookNotImplemented();
    error NotPoolManager();

    /// @notice The pool manager
    IPoolManager public immutable poolManager;

    /// @notice Only allow calls from the PoolManager contract
    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }
 
    using CurrencyLibrary for Currency;
    using CurrencySettler for Currency;
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
 
    /// Minimum threshold for donations
    uint public constant DONATE_THRESHOLD_MIN = 0.0001 ether;
 
    /// The native token address
    address public immutable NATIVE_TOKEN;
 
    /**
     * The amount of claimable tokens that are available to be `distributed` for a `PoolId`.
     *
     * @param amount0 The amount of currency0 that is available to be distributed
     * @param amount1 The amount of currency1 that is available to be distributed
     */
    struct ClaimableFees {
        uint amount0;
        uint amount1;
    }
 
    /// Maps the amount of claimable tokens that are available to be `distributed`
    /// for a `PoolId`.
    mapping (PoolId _poolId => ClaimableFees _fees) internal _poolFees;

    constructor (address _poolManager, address _nativeToken) {
        poolManager = IPoolManager(_poolManager);
        NATIVE_TOKEN = _nativeToken;
        validateHookAddress();
    }

    /// @notice Validates the deployed hook address agrees with the expected permissions
    function validateHookAddress() internal view {
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }
 
    function poolFees(PoolKey calldata _poolKey) public view returns (ClaimableFees memory) {
        return _poolFees[_poolKey.toId()];
    }
 
    function depositFees(PoolKey calldata _poolKey, uint _amount0, uint _amount1) public {
        _poolFees[_poolKey.toId()].amount0 += _amount0;
        _poolFees[_poolKey.toId()].amount1 += _amount1;
    }
 
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData) external override onlyPoolManager returns (bytes4 selector_, BeforeSwapDelta beforeSwapDelta_, uint24 swapFee_) {
 
        PoolId poolId = key.toId();
 
        if (!params.zeroForOne && _poolFees[poolId].amount1 != 0) {
 
            uint tokenIn;
            uint ethOut;
 
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
 
            if (params.amountSpecified >= 0) {
 
                uint amountSpecified = (uint(params.amountSpecified) > _poolFees[poolId].amount1) ? _poolFees[poolId].amount1 : uint(params.amountSpecified);
 
                (, ethOut, tokenIn, ) = SwapMath.computeSwapStep({
                    sqrtPriceCurrentX96: sqrtPriceX96,
                    sqrtPriceTargetX96: params.sqrtPriceLimitX96,
                    liquidity: poolManager.getLiquidity(poolId),
                    amountRemaining: int(amountSpecified),
                    feePips: 0
                });
 
                beforeSwapDelta_ = toBeforeSwapDelta(-int128(int(tokenIn)), int128(int(ethOut)));
 
            } else {
 
                (, ethOut, tokenIn, ) = SwapMath.computeSwapStep({
                    sqrtPriceCurrentX96: sqrtPriceX96,
                    sqrtPriceTargetX96: params.sqrtPriceLimitX96,
                    liquidity: poolManager.getLiquidity(poolId),
                    amountRemaining: int(_poolFees[poolId].amount1),
                    feePips: 0
                });
 
                if (ethOut > uint(-params.amountSpecified)) {
                    uint percentage = (uint(-params.amountSpecified) * 1e18) / ethOut;
                    tokenIn = (tokenIn * percentage) / 1e18;
                }
 
                beforeSwapDelta_ = toBeforeSwapDelta(int128(int(ethOut)), -int128(int(tokenIn)));
            }
 
            _poolFees[poolId].amount0 += ethOut;
            _poolFees[poolId].amount1 -= tokenIn;
 
            poolManager.sync(key.currency0);
            poolManager.sync(key.currency1);
 
            poolManager.take(key.currency0, address(this), ethOut);
            key.currency1.settle(poolManager, address(this), tokenIn, false);
        }
 
        return (IHooks.beforeSwap.selector, beforeSwapDelta_, 0);
    }
 
    /**
     * Once a swap has been made, we distribute fees to our LPs and emit our price update event.
     */
    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata hookData) external override onlyPoolManager returns (bytes4 selector_, int128 hookDeltaUnspecified_) {
 
        // Trigger LP reward distribution if fees are available
        _distributeFees(key);
 
        // No additional delta adjustment required
        return (IHooks.afterSwap.selector, 0);
    }
 
    /**
     * Takes a collection address and, if there is sufficient fees available to
     * claim, will call the `donate` function against the mapped Uniswap V4 pool.
     */
    function _distributeFees(PoolKey calldata _poolKey) internal {
 
        PoolId poolId = _poolKey.toId();
        uint donateAmount = _poolFees[poolId].amount0;
 
        if (donateAmount < DONATE_THRESHOLD_MIN) {
            return;
        }
    
        BalanceDelta delta = poolManager.donate(_poolKey, donateAmount, 0, '');
 
        // settle token0 after donation
        _poolKey.currency0.settle(poolManager, address(this), donateAmount, false);
 
        _poolFees[poolId].amount0 -= donateAmount;
    }

    /// @inheritdoc IHooks
    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata) 
        external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterAddLiquidity(
        address, 
        PoolKey calldata, 
        ModifyLiquidityParams calldata, 
        BalanceDelta, 
        BalanceDelta, 
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    /// @inheritdoc IHooks
    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external pure returns (bytes4) {
        revert HookNotImplemented();
    }
 
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }
}