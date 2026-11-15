// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { Verdicts } from "./Verdicts.sol";

/// @title TallyReactive
/// @notice Lives on Reactive Lasna and runs the whole loop with no server, across two chains: the board and the feed
///         on the origin chain (Base Sepolia), the vault on the destination chain (Unichain Sepolia).
///         - a sealed LONG or SHORT verdict on the board opens a paper position in the vault;
///         - a price range that touches a position's stop or target closes it, with the ledger's candle rule;
///         - the vault's own events confirm every open and close, so this contract's view never drifts from it.
///         Pausing stops new positions only: closes keep working, so a pause can never trap a position.
contract TallyReactive is AbstractReactive {
    enum State { None, Opening, Open, Closing }

    struct Position {
        bytes32 symbol;
        uint8 side;
        State state;
        uint64 coveredUntil; // every price before this time has been checked against the levels
        uint256 stop;
        uint256 target;
    }

    // What happened to an input, emitted on Lasna so every decision has a trace next to its reactive transaction.
    uint8 public constant OPEN_REQUESTED = 1;
    uint8 public constant CLOSE_AT_STOP = 2;
    uint8 public constant CLOSE_AT_TARGET = 3;
    uint8 public constant SKIP_NOT_A_POSITION = 4;
    uint8 public constant SKIP_PAUSED = 5;
    uint8 public constant SKIP_FULL = 6;
    uint8 public constant SKIP_DUPLICATE = 7;
    uint8 public constant SKIP_NO_VAULT = 8;
    uint8 public constant CONFIRMED_OPEN = 9;
    uint8 public constant FINISHED = 10;
    uint8 public constant GAP_IN_COVERAGE = 11; // a range started after the position's coverage ended: applied, flagged
    uint8 public constant SKIP_RANGE_BEFORE_OPEN = 12; // a range started before the position was covered: refused

    event Decided(uint256 indexed seq, bytes32 indexed symbol, uint8 indexed what, uint256 originBlock);

    error NotOwner();
    error VaultAlreadySet();
    error UnexpectedLog();
    error ZeroAddress();

    uint256 public constant VERDICT_TOPIC =
        uint256(keccak256("VerdictSealed(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)"));
    uint256 public constant PRICE_TOPIC =
        uint256(keccak256("PriceRange(bytes32,uint256,uint256,uint256,uint256,uint256,bytes32)"));
    uint256 public constant OPENED_TOPIC =
        uint256(keccak256("PositionOpened(uint256,bytes32,uint8,uint256,uint256,uint256,bytes32,uint256,uint256,uint256)"));
    uint256 public constant REJECTED_TOPIC = uint256(keccak256("OpenRejected(uint256,bytes32,uint8)"));
    uint256 public constant CLOSED_TOPIC =
        uint256(keccak256("PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)"));
    uint256 public constant IGNORED_TOPIC = uint256(keccak256("CloseIgnored(uint256,bytes32)"));

    uint64 public constant CALLBACK_GAS = 600_000;
    uint256 public constant MAX_OPEN_PER_SYMBOL = 8; // bounds the loop a price range runs

    address public immutable owner;
    uint256 public immutable originChainId; // the board and the feed
    uint256 public immutable destChainId; // the vault
    address public immutable board;
    address public immutable feed;
    address public vault;
    bool public paused;
    mapping(bytes32 => uint256) public lastClose; // the close of the latest range per symbol: the mark sent with an open

    mapping(uint256 => Position) public positions;
    mapping(bytes32 => uint256[]) private _live; // seqs per symbol that the vault has not finished yet

    constructor(uint256 originChainId_, uint256 destChainId_, address board_, address feed_) payable {
        if (board_ == address(0) || feed_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        originChainId = originChainId_;
        destChainId = destChainId_;
        board = board_;
        feed = feed_;
        SYSTEM.subscribe(originChainId_, board_, VERDICT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(originChainId_, feed_, PRICE_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice The vault needs this contract's address, so it is deployed after and wired in once.
    function setVault(address vault_) external onlyOwner {
        if (vault != address(0) || vault_ == address(0)) revert VaultAlreadySet();
        vault = vault_;
        uint256[4] memory topics = [OPENED_TOPIC, REJECTED_TOPIC, CLOSED_TOPIC, IGNORED_TOPIC];
        for (uint256 i; i < topics.length; ++i) {
            SYSTEM.subscribe(destChainId, vault_, topics[i], REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
    }

    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
    }

    function live(bytes32 symbol) external view returns (uint256[] memory) {
        return _live[symbol];
    }

    /// @dev Each source counts only on its own chain: the same address on another chain is someone else's contract.
    function react(LogRecord calldata log_) external onlySystem {
        bool origin = log_.chainId == originChainId;
        if (origin && log_.contractAddress == board && log_.topic0 == VERDICT_TOPIC) _onVerdict(log_);
        else if (origin && log_.contractAddress == feed && log_.topic0 == PRICE_TOPIC) _onPrice(log_);
        else if (log_.chainId == destChainId && log_.contractAddress == vault && vault != address(0)) _onVault(log_);
        else revert UnexpectedLog();
    }

    function _onVerdict(LogRecord calldata log_) internal {
        uint256 seq = log_.topic1;
        bytes32 symbol = bytes32(log_.topic2);
        (uint8 action, uint256 entry, uint256 stop, uint256 target, uint256 size, bytes32 dossierHash) =
            abi.decode(log_.data, (uint8, uint256, uint256, uint256, uint256, bytes32));
        uint8 skip = !Verdicts.isPosition(action) ? SKIP_NOT_A_POSITION
            : paused ? SKIP_PAUSED
            : vault == address(0) ? SKIP_NO_VAULT
            : positions[seq].state != State.None ? SKIP_DUPLICATE
            : _live[symbol].length >= MAX_OPEN_PER_SYMBOL ? SKIP_FULL
            : 0;
        if (skip != 0) {
            emit Decided(seq, symbol, skip, log_.blockNumber);
            return;
        }
        positions[seq] = Position(symbol, action, State.Opening, 0, stop, target);
        _live[symbol].push(seq);
        _callback(abi.encodeWithSignature(
            "open(address,uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32,uint256,uint256)",
            address(0), seq, symbol, action, entry, stop, target, size, dossierHash, log_.blockNumber, lastClose[symbol]
        ));
        emit Decided(seq, symbol, OPEN_REQUESTED, log_.blockNumber);
    }

    /// @dev A range applies to a position only from the position's coverage on, so a price from before the open can
    ///      never close it; a range that leaves time unchecked is still applied, and the gap is flagged on-chain.
    function _onPrice(LogRecord calldata log_) internal {
        bytes32 symbol = bytes32(log_.topic1);
        (uint256 low, uint256 high, uint256 close, uint256 fromTime, uint256 toTime,) =
            abi.decode(log_.data, (uint256, uint256, uint256, uint256, uint256, bytes32));
        lastClose[symbol] = close;
        uint256[] storage seqs = _live[symbol];
        for (uint256 i; i < seqs.length; ++i) {
            uint256 seq = seqs[i];
            Position storage p = positions[seq];
            if (p.state != State.Open || toTime <= p.coveredUntil) continue;
            if (fromTime < p.coveredUntil) {
                emit Decided(seq, symbol, SKIP_RANGE_BEFORE_OPEN, log_.blockNumber);
                continue;
            }
            if (fromTime > p.coveredUntil) emit Decided(seq, symbol, GAP_IN_COVERAGE, log_.blockNumber);
            p.coveredUntil = uint64(toTime);
            uint8 reason = Verdicts.hit(p.side, low, high, p.stop, p.target);
            if (reason == Verdicts.NO_HIT) continue;
            p.state = State.Closing;
            _callback(abi.encodeWithSignature(
                "close(address,uint256,uint8,uint256,uint256)",
                address(0), seq, reason, Verdicts.touchedBy(p.side, reason, low, high), log_.blockNumber
            ));
            emit Decided(seq, symbol, reason == Verdicts.STOP ? CLOSE_AT_STOP : CLOSE_AT_TARGET, log_.blockNumber);
        }
    }

    function _onVault(LogRecord calldata log_) internal {
        uint256 seq = log_.topic1;
        bytes32 symbol = bytes32(log_.topic2);
        if (log_.topic0 == OPENED_TOPIC) {
            Position storage p = positions[seq];
            if (p.state == State.Opening) {
                (,,,,,,, uint256 openedAt) =
                    abi.decode(log_.data, (uint8, uint256, uint256, uint256, bytes32, uint256, uint256, uint256));
                p.state = State.Open;
                p.coveredUntil = uint64((openedAt + 59) / 60 * 60); // the first whole minute: candles are 1 minute
                emit Decided(seq, symbol, CONFIRMED_OPEN, log_.blockNumber);
            }
        } else if (log_.topic0 == REJECTED_TOPIC || log_.topic0 == CLOSED_TOPIC || log_.topic0 == IGNORED_TOPIC) {
            _finish(symbol, seq);
            emit Decided(seq, symbol, FINISHED, log_.blockNumber);
        } else {
            revert UnexpectedLog();
        }
    }

    function _finish(bytes32 symbol, uint256 seq) internal {
        delete positions[seq];
        uint256[] storage seqs = _live[symbol];
        for (uint256 i; i < seqs.length; ++i) {
            if (seqs[i] == seq) {
                seqs[i] = seqs[seqs.length - 1];
                seqs.pop();
                return;
            }
        }
    }

    function _callback(bytes memory payload) internal {
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: destChainId,
            recipient: vault,
            gasLimit: CALLBACK_GAS,
            payload: payload
        }));
    }

    /// @notice Pays any debt to the system contract from this contract's balance; anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Returns unspent lREACT to the owner (for example when the deployment is retired).
    function withdraw(uint256 amount) external onlyOwner {
        _pay(payable(owner), amount);
    }
}
