// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";

// A CSMM is a pricing curve that follows the invariant `x + y = k`
// instead of the invariant `x * y = k` used by Uniswap v3 and v4.

// This is theoretically the ideal curve for stablecoins or pegged pairs (stETH/ETH)
// In practice, we don't usually see this in prod since depegs can happen and we don't want exact equal amounts
// But it is a nice little custom curve hook example.

contract CSMM is BaseHook {
    using CurrencySettler for Currency;

    error AddLiquidityThrougHook(); // error to throw when someone tries adding liquidity directly to the PoolManager


    // The following two event types are standardized formats for swaps or modified liquidity
    // outside of traditional methods, so that the data can be picked up
    event HookSwap(
        bytes32 indexed id, // v4 pool id
        address indexed sender, // router of the swap
        int128 amount0,
        int128 amount1,
        uint128 hookLPfeeAmount0,
        uint128 hookLPfeeAmount1
    );

    event HookModifyLiquidity(
        bytes32 indexed id, // v4 pool id
        address indexed sender, // router address
        int128 amount0,
        int128 amount1
    );

    struct CallbackData {
        uint256 amountEach; // amount of each token to add as liquidity
        Currency currency0;
        Currency currency1;
        address sender;
        }

    constructor(IPoolManager poolManager) BaseHook(poolManager) {}

    function getHookPermissions() public pure override returns(
        Hooks.Permissions memory
    ) {
        return
            Hooks.Permissions({
                beforeInitialize: false,
                afterInitialize: false,
                beforeAddLiquidity: true, // Don't allow adding liquidity normally
                afterAddLiquidity: false,
                beforeRemoveLiquidity: false,
                afterRemoveLiquidity: false,
                beforeSwap: true, // Override how swaps are done
                afterSwap: false,
                beforeDonate: false,
                afterDonate: false,
                beforeSwapReturnDelta: true, //Allow beforeSwap to return a custom delta
                afterSwapReturnDelta: false,
                afterAddLiquidityReturnDelta: false,
                afterRemoveLiquidityReturnDelta: false
            });
        }

    // Don't allow adding liquidity directly to the PoolManager
    function beforeAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure override returns (bytes4) {
        revert AddLiquidityThrougHook();
    }

    // Custom add liquidity function
    function addLiquidity(PoolKey calldata key, uint256 amountEach) external{
        // Unlocked Pool Manager with our callback data
        poolManager.unlock(
            abi.encode(
                CallbackData(
                    amountEach,
                    key.currency0,
                    key.currency1,
                    msg.sender
                )
            )
        );
        
        // Copied from event HookModifyLiquidity and edited
        emit HookModifyLiquidity(
            PoolId.unwrap(key.toId()), // Convert PoolKey -> PoolId -> bytes32
            address(this), //router address
            int128(uint128(amountEach)),
            int128(uint128(amountEach))
        );
    }

    function _beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        /**
        1. Get the absolute value that the user wants to swap
        2. Create a BeforeSwapDelta that takes (-amountSpecified, +amountSpecified)
        3. Account for balances with mint/burns
        */
        // 1. Get the absolute value that the user wants to swap
        uint256 amountInOutPositive = params.amountSpecified > 0
            ? uint256((params.amountSpecified))
            : uint256((-params.amountSpecified));
        
        // BalanceDelta is a packed value of (currency0Amount, currency1Amount)
        // BeforeSwapDelta varies such that it is not sorted by token0 and token1.
        // Instead, it is sorted by "specifiedCurrency" and "unspecifiedCurrency:

        // Specified Currency is the currency in which the user is specifying the amount they're swapping for.
        // Unspecified Currency is the other currency in the pair.

        // For example, in an ETH/USDC pool, there are 4 possible swap cases:

        // 1. ETH for USDC Input for Output (amountSpecified = negative value representing ETH)
        // 2. ETH for USDC with Exact Output for Input (amountSpecified = positive value representing USDC)
        // 3. USDC for ETH with Exact Inut for Output ( amountSpecified = negative value representing USDC)
        // 4. USDC for ETH with Exact Output for Input (amountSpecified = positive value representing ETH)

        // In case 1:
        // -> the user is specifying their swap amount in terms of ETH, so the specifiedCurrency is ETH
        // -> the unspecifiedCurrency is USDC

        // In case 2:
        // -> the user is specifying their swap amount in terms of USDC, so the specifiedCurrency is USDC
        // -> the unspecifiedCurrency is ETH

        // In case 3:
        // -> the user is specifying their swap amount in terms of USDC, so the specifiedCurrency is USDC
        // -> the unspecifiedCurrency is ETH

        // In case 4:
        // -> the user is specifying their swap amount in terms of ETH, so the specifiedCurrency is ETH
        // -> the unspecifiedCurrency is USDC

        // -----------------

        // Assume zeroForOne is true (without loss of generality)
        // Assume abs(amountSpecified) = 100

        // For an exactg input swap where amountSpecified is negative (-100)
        // specified token = token0
        // unspecified token = token1
        // we set the deltaSpecified = -(-100) = 100
        // we set the deltaUnspecified = -100
        // -> i.e. hook is owed 100 specified token (token0) by Pool Manager (that comes from the user)
        // -> and hook owes 100 unspecified token (token1) to the Pool Manager (that goes to the user)

        // For an exact output swap where amountSpecified is positive (100)
        // -> specified token = token1
        // -> unspecified token = token0
        // we set the deltaSpecified = -(+100) = -100
        // we set the deltaUnspecified = -100
        // -> i.e. hook owes 100 specified token (token1) to Pool Manager (that goes to the user)
        // -> and hook is owed 100 unspecified token (token0) by Pool Manager (that comes from the user)

        // In either case, we can design BeforeSwapDelta as (-params.amountSpecified, params.amountSpecified)

        BeforeSwapDelta beforeSwapDelta = toBeforeSwapDelta(
            int128(-params.amountSpecified), // So `specifiedAmount` = +100
            int128(params.amountSpecified) // Unspecified amount (output delta) = -100
        );

        if (params.zeroForOne) {
            // If user is selling Token 0 and buying Token 1
            // They will be sending token0 to the Pool Manager, creating a debit of token0 in the Pool Manager
            // We will take claim tokens for that token0 from the Pool Manager and keep it in the hook,
            // to create an equivalent credit for ourselves
            key.currency0.take(
                poolManager,
                address(this),
                amountInOutPositive,
                true // ERC-6909
            );

            // They will be receiving Token1 from the Pool Manager, creating a credit of token1 in the Pool Manager
            // We will burn claim tokens for token1 from the hook so the Pool Manager can pay the user
            key.currency1.settle(
                poolManager,
                address(this),
                amountInOutPositive,
                true // burn claim tokens from the hook
            );
        

            emit HookSwap(
                PoolId.unwrap(key.toId()),
                sender,
                -int128(uint128(amountInOutPositive)),
                int128(uint128(amountInOutPositive)),
                0,
                0
            );
        } else {
            key.currency0.settle(
                poolManager,
                address(this),
                amountInOutPositive,
                true
            );
            key.currency1.take(
                poolManager,
                address(this),
                amountInOutPositive,
                true
            );

            emit HookSwap(
                PoolId.unwrap(key.toId()),
                sender,
                int128(uint128(amountInOutPositive)),
                -int128(uint128(amountInOutPositive)),
                0,
                0
            );
        } 

        return (this.beforeSwap.selector, beforeSwapDelta, 0); // the 0 is the swap fee
    }

    function unlockCallback(
        bytes calldata data
        ) external onlyPoolManager returns (bytes memory) {
        CallbackData memory callbackData = abi.decode(data, (CallbackData));

        // Settle `amountEach` of each currency from the sender
        // i.e. Create a debit of `amountEach` of each currency with the Pool Manager
        callbackData.currency0.settle(
            poolManager,
            callbackData.sender, // The one providing the tokens
            callbackData.amountEach, // Amount of tokens that sender will be providing to the Pool Manager
            false // `burn` = `false` i.e. we're actually transferring tokens, not burning ERC-6909 Coaim Tokens
        );
        callbackData.currency1.settle(
            poolManager,
            callbackData.sender,
            callbackData.amountEach,
            false
        );

        // Since we didn't go through the regular "modify liquidity" flow,
        // the Pool Manager just has a debit of `amountEach` of each currency from us
        // We can, in exchange, get back ERC-6906 claim tokens for `amountEach` of each currency
        // to create a credit of `amountEach` of each currency to us.
        // that balances out the debit

        // We will store those claim tokens with the hook, so when swaps take place
        // liquidity from our CSMM can be used by minting/burning claim tokens the hook owns.
        callbackData.currency0.take(
            poolManager,
            address(this), // Giving it to this hook
            callbackData.amountEach,
            true // true = mint claim tokens for the hook, equivalent to the money we just deposited to the Pool Manager
        );
        callbackData.currency1.take(
            poolManager,
            address(this),
            callbackData.amountEach,
            true
        );

        return "";
    }
    
}