// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

/// @title LoopReceiver
/// @notice Destination side of the latency probe. Only the callback proxy may call `pong`, and only on behalf of
///         our reactive contract; each pong records how long the loop took, in seconds and in origin blocks.
contract LoopReceiver is AbstractCallback {
    event Pong(uint256 indexed id, uint256 sentAt, uint256 receivedAt, uint256 originBlock, uint256 receivedBlock);

    uint256 public pongs;

    constructor(IPayable proxy_, address reactive_) payable AbstractCallback(proxy_, reactive_) {}

    function pong(address reactive_, uint256 id, uint256 sentAt, uint256 originBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        pongs++;
        emit Pong(id, sentAt, block.timestamp, originBlock, block.number);
    }

    /// @notice Pays any debt to the callback proxy from this contract's balance; anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }
}
