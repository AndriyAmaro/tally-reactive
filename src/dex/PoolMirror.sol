// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { DexMath } from "./DexMath.sol";
import { IPoolManager, IUnlockCallback, ModifyLiquidityParams, PoolKey, SwapParams } from "./UniswapV4.sol";

/// @title PoolMirror
/// @notice The arbitrageur of the test pools: it moves a pool's price to the exchange's with one swap whose price
///         limit is the target (a v4 swap stops exactly there), and it provides the pools' liquidity. On a real
///         market, arbitrage bots do the first job for profit; here the bridge does it so the pools trade at
///         Binance's price. Every alignment is an event, so how far a pool drifted is public.
contract PoolMirror is IUnlockCallback {
    uint8 private constant ALIGN = 0;
    uint8 private constant SEED = 1;
    // a swap larger than any balance: the price limit, not the amount, ends it
    int256 private constant UNBOUNDED_INPUT = -int256(type(int128).max);

    address public immutable owner;
    IPoolManager public immutable poolManager;

    event Aligned(bytes32 indexed poolId, uint160 fromSqrtPriceX96, uint160 toSqrtPriceX96, int128 amount0, int128 amount1);
    event Seeded(bytes32 indexed poolId, int256 liquidityDelta, int128 amount0, int128 amount1);

    error NotOwner();
    error NotPoolManager();
    error ZeroAddress();

    constructor(IPoolManager poolManager_) {
        if (address(poolManager_) == address(0)) revert ZeroAddress();
        owner = msg.sender;
        poolManager = poolManager_;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Moves the pool's price to `targetSqrtPriceX96`. Returns false when it is already there.
    function align(PoolKey calldata key, uint160 targetSqrtPriceX96) external onlyOwner returns (bool) {
        uint160 current = DexMath.sqrtPriceOf(poolManager, key);
        if (current == targetSqrtPriceX96) return false;
        SwapParams memory params = SwapParams(targetSqrtPriceX96 < current, UNBOUNDED_INPUT, targetSqrtPriceX96);
        int256 delta = abi.decode(poolManager.unlock(abi.encode(ALIGN, abi.encode(key, params))), (int256));
        (int128 amount0, int128 amount1) = DexMath.split(delta);
        emit Aligned(keccak256(abi.encode(key)), current, targetSqrtPriceX96, amount0, amount1);
        return true;
    }

    /// @notice Adds (or, negative, removes) liquidity between two ticks.
    function seed(PoolKey calldata key, int24 tickLower, int24 tickUpper, int256 liquidityDelta) external onlyOwner {
        ModifyLiquidityParams memory params = ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(0));
        int256 delta = abi.decode(poolManager.unlock(abi.encode(SEED, abi.encode(key, params))), (int256));
        (int128 amount0, int128 amount1) = DexMath.split(delta);
        emit Seeded(keccak256(abi.encode(key)), liquidityDelta, amount0, amount1);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (uint8 kind, bytes memory inner) = abi.decode(data, (uint8, bytes));
        PoolKey memory key;
        int256 delta;
        if (kind == ALIGN) {
            SwapParams memory params;
            (key, params) = abi.decode(inner, (PoolKey, SwapParams));
            delta = poolManager.swap(key, params, "");
        } else {
            ModifyLiquidityParams memory params;
            (key, params) = abi.decode(inner, (PoolKey, ModifyLiquidityParams));
            (delta,) = poolManager.modifyLiquidity(key, params, ""); // the caller's delta already includes fees
        }
        (int128 amount0, int128 amount1) = DexMath.split(delta);
        DexMath.settle(poolManager, key.currency0, amount0);
        DexMath.settle(poolManager, key.currency1, amount1);
        return abi.encode(delta);
    }
}
