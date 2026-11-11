// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Verdicts } from "./Verdicts.sol";

/// @title VerdictBoard
/// @notice Where sealed AI verdicts enter the chain. One publisher posts each verdict once, in ledger order, with
///         the hash of the dossier that holds the evidence, so every on-chain action points back to a record anyone
///         can verify offline. Any decision source can publish here; Tally Desk is the first one.
contract VerdictBoard {
    event VerdictSealed(
        uint256 indexed seq,
        bytes32 indexed symbol,
        uint8 action,
        uint256 entry,
        uint256 stop,
        uint256 target,
        uint256 size,
        bytes32 dossierHash
    );

    error NotPublisher();
    error StaleSeq(uint256 seq, uint256 lastSeq);
    error BadVerdict();
    error ZeroAddress();

    address public immutable publisher;
    uint256 public lastSeq;

    constructor(address publisher_) {
        if (publisher_ == address(0)) revert ZeroAddress();
        publisher = publisher_;
    }

    function publish(
        uint256 seq,
        bytes32 symbol,
        uint8 action,
        uint256 entry,
        uint256 stop,
        uint256 target,
        uint256 size,
        bytes32 dossierHash
    ) external {
        if (msg.sender != publisher) revert NotPublisher();
        if (seq <= lastSeq) revert StaleSeq(seq, lastSeq);
        if (action > Verdicts.WATCH) revert BadVerdict();
        if (Verdicts.isPosition(action) && (size == 0 || !Verdicts.levelsOk(action, entry, stop, target))) {
            revert BadVerdict();
        }
        lastSeq = seq;
        emit VerdictSealed(seq, symbol, action, entry, stop, target, size, dossierHash);
    }
}
