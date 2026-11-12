// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title PriceFeed
/// @notice Market prices on the destination chain, as ranges: the low, the high and the close the exchange printed
///         between `fromTime` and `toTime`. A range carries every price touched in its window, so the reactive
///         contract can apply the ledger's candle rule and no touch of a level falls between two reports. Ranges
///         never overlap or rewind; a gap between them is allowed here and flagged per position by the reactive
///         contract. Each range spans at least a minute, which bounds how many reactive transactions the feed causes.
///         Every range names the exchange its candles came from, so a fallback source is visible on-chain.
contract PriceFeed {
    event PriceRange(
        bytes32 indexed symbol, uint256 low, uint256 high, uint256 close, uint256 fromTime, uint256 toTime, bytes32 source
    );

    error NotReporter();
    error BadRange();
    error Overlap(uint256 coveredUntil, uint256 fromTime);
    error ZeroAddress();

    uint256 public constant MIN_SPAN = 1 minutes;
    uint256 public constant MAX_CLOCK_SKEW = 2 minutes; // the reporter's clock may run ahead of the chain's this much

    address public immutable reporter;
    mapping(bytes32 => uint256) public priceOf; // the last close
    mapping(bytes32 => uint256) public coveredUntil; // the end of the last range

    constructor(address reporter_) {
        if (reporter_ == address(0)) revert ZeroAddress();
        reporter = reporter_;
    }

    function report(
        bytes32 symbol,
        uint256 low,
        uint256 high,
        uint256 close,
        uint256 fromTime,
        uint256 toTime,
        bytes32 source
    ) external {
        if (msg.sender != reporter) revert NotReporter();
        if (low == 0 || low > close || close > high || toTime < fromTime + MIN_SPAN) revert BadRange();
        if (toTime > block.timestamp + MAX_CLOCK_SKEW) revert BadRange();
        if (fromTime < coveredUntil[symbol]) revert Overlap(coveredUntil[symbol], fromTime);
        priceOf[symbol] = close;
        coveredUntil[symbol] = toTime;
        emit PriceRange(symbol, low, high, close, fromTime, toTime, source);
    }
}
