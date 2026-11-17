// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPoolManager, IERC20Minimal, PoolKey } from "./UniswapV4.sol";

/// @title DexMath
/// @notice Prices between the ledger's units and a Uniswap v4 pool, and the flash-accounting chores of a swap.
///         Both tokens of every pool carry 8 decimals, the ledger's, so the pool's raw ratio is the price: quote per
///         base, 8 decimals.
library DexMath {
    uint160 internal constant MIN_SQRT_PRICE = 4295128739; // v4 TickMath.MIN_SQRT_PRICE
    uint160 internal constant MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342; // v4 MAX_SQRT_PRICE
    uint256 internal constant SCALE = 1e8;
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6)); // v4 StateLibrary: PoolManager's `_pools` mapping

    error PriceOutOfRange();
    error TransferFailed();

    /// @notice Quote per base, 8 decimals, from a pool's sqrtPriceX96 (token1 per token0, Q64.96).
    function toPrice(uint160 sqrtPriceX96, bool baseIsToken0) internal pure returns (uint256) {
        uint256 r = (uint256(sqrtPriceX96) * sqrtPriceX96) >> 96; // token1 per token0, Q96
        if (r == 0) revert PriceOutOfRange();
        return baseIsToken0 ? (r * SCALE) >> 96 : (SCALE << 96) / r;
    }

    /// @notice The sqrtPriceX96 of a price (quote per base, 8 decimals). Prices from 1 to 2**64 land well inside
    ///         v4's open range (about 2**73 to 2**115), so the result can always serve as a swap's price limit.
    function toSqrtPrice(uint256 price, bool baseIsToken0) internal pure returns (uint160) {
        if (price == 0 || price >= 1 << 64) revert PriceOutOfRange();
        uint256 ratio = baseIsToken0 ? ((price << 96) / SCALE) << 96 : ((SCALE << 96) / price) << 96; // Q192
        // sqrt of a value below 2**256 is below 2**128, so the cast is lossless
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(sqrt(ratio));
    }

    /// @notice The pool's current sqrtPriceX96, read from PoolManager storage as v4's StateLibrary does.
    function sqrtPriceOf(IPoolManager pm, PoolKey memory key) internal view returns (uint160) {
        bytes32 slot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), POOLS_SLOT));
        return uint160(uint256(pm.extsload(slot)));
    }

    /// @notice A BalanceDelta's two halves: amount0 in the high 128 bits, amount1 in the low.
    function split(int256 delta) internal pure returns (int128 amount0, int128 amount1) {
        // forge-lint: disable-next-line(unsafe-typecast)
        amount0 = int128(delta >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        amount1 = int128(delta);
    }

    /// @notice Pays what the caller owes the PoolManager in `currency` (amount < 0) or takes what it is owed (> 0).
    function settle(IPoolManager pm, address currency, int128 amount) internal {
        if (amount < 0) {
            pm.sync(currency);
            // -amount of a negative int128 fits in uint128
            // forge-lint: disable-next-line(unsafe-typecast)
            if (!IERC20Minimal(currency).transfer(address(pm), uint128(-amount))) revert TransferFailed();
            pm.settle();
        } else if (amount > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            pm.take(currency, address(this), uint128(amount));
        }
    }

    function abs(int128 x) internal pure returns (uint256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(uint128(x < 0 ? -x : x));
    }

    /// @notice Integer square root (floor), Babylonian.
    function sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x < 4) return x == 0 ? 0 : 1;
        y = x;
        uint256 z = (x >> 1) + 1;
        while (z < y) {
            y = z;
            z = (x / z + z) >> 1;
        }
    }
}
