// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Verdicts
/// @notice Shared vocabulary of the loop: verdict actions, close reasons and the stop/target rules, written once so
///         the reactive contract and the vault cannot drift apart. Prices and sizes carry 8 decimals.
library Verdicts {
    uint8 internal constant FLAT = 0;
    uint8 internal constant LONG = 1;
    uint8 internal constant SHORT = 2;
    uint8 internal constant WATCH = 3;

    uint8 internal constant NO_HIT = 0;
    uint8 internal constant STOP = 1;
    uint8 internal constant TARGET = 2;

    uint256 internal constant SCALE = 1e8;

    function isPosition(uint8 action) internal pure returns (bool) {
        return action == LONG || action == SHORT;
    }

    /// @notice A long needs stop < entry < target; a short needs target < entry < stop.
    function levelsOk(uint8 side, uint256 entry, uint256 stop, uint256 target) internal pure returns (bool) {
        if (side == LONG) return stop < entry && entry < target;
        if (side == SHORT) return target < entry && entry < stop;
        return false;
    }

    /// @notice Which level, if any, a price range [low, high] has touched: the ledger's candle rule, stop first.
    function hit(uint8 side, uint256 low, uint256 high, uint256 stop, uint256 target) internal pure returns (uint8) {
        if (side == LONG) {
            if (low <= stop) return STOP;
            if (high >= target) return TARGET;
        } else if (side == SHORT) {
            if (high >= stop) return STOP;
            if (low <= target) return TARGET;
        }
        return NO_HIT;
    }

    /// @notice The end of the range that touched the level: a long's stop and a short's target are touched by the low.
    function touchedBy(uint8 side, uint8 reason, uint256 low, uint256 high) internal pure returns (uint256) {
        return (side == LONG) == (reason == STOP) ? low : high;
    }

    /// @notice Paper result of closing at `exit`: (exit - entry) * direction * size, the ledger's own formula.
    function pnl(uint8 side, uint256 entry, uint256 exit, uint256 size) internal pure returns (int256) {
        // Prices and sizes are 8-decimal market values, far below 2**255, so these casts are lossless.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 move = int256(exit) - int256(entry);
        if (side == SHORT) move = -move;
        // forge-lint: disable-next-line(unsafe-typecast)
        return move * int256(size) / int256(SCALE);
    }
}
