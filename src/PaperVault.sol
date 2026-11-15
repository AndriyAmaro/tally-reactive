// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { Verdicts } from "./Verdicts.sol";

/// @title PaperVault
/// @notice Executes the reactive contract's decisions as paper positions, one per verdict, with the ledger's rules:
///         entry at the verdict's entry, exit at the stop or the target, result (exit - entry) * direction * size.
///         It may live on another chain than the verdicts and prices: it reads neither, and the mark at open comes
///         with the callback. Only the callback proxy may call it, and only for our reactive contract. Business problems never revert:
///         they are reported as events, so the reactive contract always learns the outcome and never keeps a ghost.
contract PaperVault is AbstractCallback {
    struct Position {
        bytes32 symbol;
        uint8 side;
        bool closed;
        uint256 entry;
        uint256 stop;
        uint256 target;
        uint256 size;
    }

    event PositionOpened(
        uint256 indexed seq,
        bytes32 indexed symbol,
        uint8 side,
        uint256 entry,
        uint256 markAtOpen,
        uint256 size,
        bytes32 dossierHash,
        uint256 verdictBlock,
        uint256 openedBlock,
        uint256 openedAt
    );
    event OpenRejected(uint256 indexed seq, bytes32 indexed symbol, uint8 reason);
    event PositionClosed(
        uint256 indexed seq,
        bytes32 indexed symbol,
        uint8 reason,
        uint256 exit,
        uint256 triggerPrice,
        int256 pnl,
        uint256 triggerBlock,
        uint256 closedBlock
    );
    event CloseIgnored(uint256 indexed seq, bytes32 indexed symbol);

    error NotOwner();
    error ZeroAddress();

    uint8 public constant REJECT_DUPLICATE = 1;
    uint8 public constant REJECT_BAD_LEVELS = 2;

    address public immutable owner;
    mapping(uint256 => Position) public positions;
    int256 public realizedPnl;
    uint256 public openedCount;
    uint256 public closedCount;

    constructor(IPayable proxy_, address reactive_) payable AbstractCallback(proxy_, reactive_) {
        if (reactive_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
    }

    function open(
        address reactive_,
        uint256 seq,
        bytes32 symbol,
        uint8 side,
        uint256 entry,
        uint256 stop,
        uint256 target,
        uint256 size,
        bytes32 dossierHash,
        uint256 verdictBlock,
        uint256 markAtOpen
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        if (positions[seq].side != 0) {
            emit OpenRejected(seq, symbol, REJECT_DUPLICATE);
            return;
        }
        if (size == 0 || !Verdicts.levelsOk(side, entry, stop, target)) {
            emit OpenRejected(seq, symbol, REJECT_BAD_LEVELS);
            return;
        }
        positions[seq] = Position(symbol, side, false, entry, stop, target, size);
        openedCount++;
        emit PositionOpened(
            seq, symbol, side, entry, markAtOpen, size, dossierHash, verdictBlock, block.number, block.timestamp
        );
    }

    function close(address reactive_, uint256 seq, uint8 reason, uint256 triggerPrice, uint256 triggerBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        Position storage p = positions[seq];
        if (p.side == 0 || p.closed || (reason != Verdicts.STOP && reason != Verdicts.TARGET)) {
            emit CloseIgnored(seq, p.symbol);
            return;
        }
        p.closed = true;
        uint256 exit = reason == Verdicts.STOP ? p.stop : p.target;
        int256 result = Verdicts.pnl(p.side, p.entry, exit, p.size);
        realizedPnl += result;
        closedCount++;
        emit PositionClosed(seq, p.symbol, reason, exit, triggerPrice, result, triggerBlock, block.number);
    }

    /// @notice Pays any debt to the callback proxy from this contract's balance; anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Returns unspent gas money to the owner (for example when the deployment is retired).
    function withdraw(uint256 amount) external {
        if (msg.sender != owner) revert NotOwner();
        _pay(payable(owner), amount);
    }
}
