// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

/// @title LoopReactive
/// @notice Lives on Reactive Lasna. Hears `Ping` on the origin chain and asks for a `pong` callback on the
///         destination chain, carrying the origin timestamp and block so the receiver can measure the loop.
contract LoopReactive is AbstractReactive {
    error NotOwner();
    error NoDestination();
    error UnexpectedLog();

    uint256 public constant PING_TOPIC = uint256(keccak256("Ping(uint256,uint256)"));
    uint64 public constant CALLBACK_GAS = 500_000; // the proxy keeps its own overhead out of this limit

    address public immutable owner;
    uint256 public immutable originChainId;
    address public immutable origin;
    uint256 public immutable destinationChainId;
    address public destination;

    constructor(uint256 originChainId_, address origin_, uint256 destinationChainId_) payable {
        owner = msg.sender;
        originChainId = originChainId_;
        origin = origin_;
        destinationChainId = destinationChainId_;
        SYSTEM.subscribe(originChainId_, origin_, PING_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice The receiver is deployed after this contract (it needs our address), so it is wired in later.
    function setDestination(address destination_) external {
        if (msg.sender != owner) revert NotOwner();
        if (destination_ == address(0)) revert NoDestination();
        destination = destination_;
    }

    function react(LogRecord calldata log_) external onlySystem {
        if (log_.chainId != originChainId || log_.contractAddress != origin || log_.topic0 != PING_TOPIC) {
            revert UnexpectedLog();
        }
        if (destination == address(0)) revert NoDestination();
        uint256 sentAt = abi.decode(log_.data, (uint256));
        bytes memory payload = abi.encodeWithSignature(
            "pong(address,uint256,uint256,uint256)", address(0), log_.topic1, sentAt, log_.blockNumber
        );
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: destinationChainId,
            recipient: destination,
            gasLimit: CALLBACK_GAS,
            payload: payload
        }));
    }

    /// @notice Pays any debt to the system contract from this contract's balance; anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }
}
