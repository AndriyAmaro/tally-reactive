// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title LoopOrigin
/// @notice Origin side of the latency probe: each `ping` emits the event the reactive contract listens to.
contract LoopOrigin {
    event Ping(uint256 indexed id, uint256 sentAt);

    uint256 public nextId;

    function ping() external returns (uint256 id) {
        id = nextId++;
        emit Ping(id, block.timestamp);
    }
}
