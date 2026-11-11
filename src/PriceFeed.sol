// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title PriceFeed
/// @notice Market price mirror on the destination chain. Like an oracle with a deviation threshold, it only takes a
///         new price after a move of at least MIN_MOVE_BPS, or once the last one is HEARTBEAT old. That bounds how
///         many reactive transactions the feed can cause, which is what keeps the loop affordable.
contract PriceFeed {
    event PriceUpdated(bytes32 indexed symbol, uint256 price, uint256 observedAt);

    error NotReporter();
    error BadPrice();
    error MoveTooSmall(uint256 last, uint256 price);
    error ZeroAddress();

    uint256 public constant MIN_MOVE_BPS = 20; // 0.20%
    uint256 public constant HEARTBEAT = 1 hours;

    address public immutable reporter;
    mapping(bytes32 => uint256) public priceOf;
    mapping(bytes32 => uint256) public updatedAt;

    constructor(address reporter_) {
        if (reporter_ == address(0)) revert ZeroAddress();
        reporter = reporter_;
    }

    /// @param observedAt when the reporter saw the price at the exchange (unix seconds), kept for latency analysis
    function report(bytes32 symbol, uint256 price, uint256 observedAt) external {
        if (msg.sender != reporter) revert NotReporter();
        if (price == 0) revert BadPrice();
        uint256 last = priceOf[symbol];
        if (last != 0 && block.timestamp < updatedAt[symbol] + HEARTBEAT && moveBps(last, price) < MIN_MOVE_BPS) {
            revert MoveTooSmall(last, price);
        }
        priceOf[symbol] = price;
        updatedAt[symbol] = block.timestamp;
        emit PriceUpdated(symbol, price, observedAt);
    }

    function moveBps(uint256 from, uint256 to) public pure returns (uint256) {
        return (from > to ? from - to : to - from) * 10_000 / from;
    }
}
