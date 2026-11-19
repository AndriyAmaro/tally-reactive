// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { Verdicts } from "./Verdicts.sol";
import { DexMath } from "./dex/DexMath.sol";
import { PoolKey } from "./dex/UniswapV4.sol";

/// @title PoolReactive
/// @notice The DEX loop with nothing of ours between the market and a close. Lives on Reactive Lasna:
///         - a sealed LONG or SHORT verdict on the board (Base Sepolia) opens a position: a Uniswap v4 swap by the
///           vault on Unichain Sepolia, its price band set from the pool's own last swap;
///         - every swap in a market's v4 pool reaches this contract, and the price that swap left the pool at closes
///           any position whose stop or target it reached, stop first. No price feed, no relay: the pool is the market;
///         - an order anyone arms on the vault (a stop and a target on an asset) is picked up from the vault's event
///           and closed the same way;
///         - the vault's own events confirm every open and close, so this contract's view never drifts from it.
///         Pausing stops new verdict positions only: closes and orders keep working, so a pause can never trap one.
contract PoolReactive is AbstractReactive {
    enum State { None, Opening, Open, Closing }

    struct Position {
        bytes32 symbol;
        uint8 side;
        State state;
        uint256 stop;
        uint256 target;
    }

    struct Market {
        bytes32 symbol;
        bool baseIsToken0;
    }

    // What happened to an input, emitted on Lasna so every decision has a trace next to its reactive transaction.
    // Codes 1 to 10 mean what they mean in TallyReactive, so one trace tool reads both.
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
    uint8 public constant ORDER_ARMED = 13;

    event Decided(uint256 indexed seq, bytes32 indexed symbol, uint8 indexed what, uint256 originBlock);
    event MarketAdded(bytes32 indexed symbol, bytes32 indexed poolId, bool baseIsToken0);

    error NotOwner();
    error VaultAlreadySet();
    error UnexpectedLog();
    error ZeroAddress();
    error BadMarket();
    error MarketExists();

    uint256 public constant VERDICT_TOPIC =
        uint256(keccak256("VerdictSealed(uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32)"));
    uint256 public constant SWAP_TOPIC =
        uint256(keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)"));
    uint256 public constant OPENED_TOPIC =
        uint256(keccak256("PositionOpened(uint256,bytes32,uint8,uint256,uint256,uint256,bytes32,uint256,uint256,uint256)"));
    uint256 public constant REJECTED_TOPIC = uint256(keccak256("OpenRejected(uint256,bytes32,uint8)"));
    uint256 public constant CLOSED_TOPIC =
        uint256(keccak256("PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)"));
    uint256 public constant IGNORED_TOPIC = uint256(keccak256("CloseIgnored(uint256,bytes32)"));
    uint256 public constant ORDER_TOPIC =
        uint256(keccak256("OrderPlaced(uint256,bytes32,uint8,uint256,uint256,uint256,address,bool)"));
    uint256 public constant CANCELLED_TOPIC = uint256(keccak256("OrderCancelled(uint256,bytes32)"));

    uint64 public constant CALLBACK_GAS = 600_000;
    uint256 public constant MAX_OPEN_PER_SYMBOL = 8; // verdict positions; the vault caps orders on its side
    uint256 public constant ORDER_SEQ_BASE = 1 << 128; // the vault numbers orders from here, verdicts stay below

    address public immutable owner;
    uint256 public immutable originChainId; // the board
    uint256 public immutable destChainId; // the pools and the vault
    address public immutable board;
    address public immutable poolManager;
    address public immutable quote;
    address public vault;
    bool public paused;
    mapping(bytes32 => uint256) public lastPrice; // the price the latest swap left each market's pool at
    mapping(bytes32 => bytes32) public poolOf; // symbol to v4 pool id
    mapping(bytes32 => Market) public marketOf; // v4 pool id to market

    mapping(uint256 => Position) public positions;
    mapping(bytes32 => uint256[]) private _live; // seqs per symbol that the vault has not finished yet

    constructor(uint256 originChainId_, uint256 destChainId_, address board_, address poolManager_, address quote_)
        payable
    {
        if (board_ == address(0) || poolManager_ == address(0) || quote_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        originChainId = originChainId_;
        destChainId = destChainId_;
        board = board_;
        poolManager = poolManager_;
        quote = quote_;
        SYSTEM.subscribe(originChainId_, board_, VERDICT_TOPIC, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Follows the swaps of the pool a symbol trades in, under the vault's own rules: the quote token on one
    ///         side, no hook, once per symbol. Only that pool's swaps are delivered (the pool id is topic 1).
    function addMarket(bytes32 symbol, PoolKey calldata key) external onlyOwner {
        bool baseIsToken0 = key.currency1 == quote;
        if (key.hooks != address(0) || (!baseIsToken0 && key.currency0 != quote) || key.currency0 == key.currency1) {
            revert BadMarket();
        }
        bytes32 poolId = keccak256(abi.encode(key));
        if (poolOf[symbol] != bytes32(0) || marketOf[poolId].symbol != bytes32(0)) revert MarketExists();
        poolOf[symbol] = poolId;
        marketOf[poolId] = Market(symbol, baseIsToken0);
        SYSTEM.subscribe(destChainId, poolManager, SWAP_TOPIC, uint256(poolId), REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit MarketAdded(symbol, poolId, baseIsToken0);
    }

    /// @notice The vault needs this contract's address, so it is deployed after and wired in once.
    function setVault(address vault_) external onlyOwner {
        if (vault != address(0) || vault_ == address(0)) revert VaultAlreadySet();
        vault = vault_;
        uint256[6] memory topics =
            [OPENED_TOPIC, REJECTED_TOPIC, CLOSED_TOPIC, IGNORED_TOPIC, ORDER_TOPIC, CANCELLED_TOPIC];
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
        bool dest = log_.chainId == destChainId;
        if (log_.chainId == originChainId && log_.contractAddress == board && log_.topic0 == VERDICT_TOPIC) {
            _onVerdict(log_);
        } else if (dest && log_.contractAddress == poolManager && log_.topic0 == SWAP_TOPIC) {
            _onSwap(log_);
        } else if (dest && log_.contractAddress == vault && vault != address(0)) {
            _onVault(log_);
        } else {
            revert UnexpectedLog();
        }
    }

    function _onVerdict(LogRecord calldata log_) internal {
        uint256 seq = log_.topic1;
        bytes32 symbol = bytes32(log_.topic2);
        (uint8 action, uint256 entry, uint256 stop, uint256 target, uint256 size, bytes32 dossierHash) =
            abi.decode(log_.data, (uint8, uint256, uint256, uint256, uint256, bytes32));
        uint8 skip = !Verdicts.isPosition(action) ? SKIP_NOT_A_POSITION
            : paused ? SKIP_PAUSED
            : vault == address(0) ? SKIP_NO_VAULT
            : positions[seq].state != State.None || seq >= ORDER_SEQ_BASE ? SKIP_DUPLICATE
            : _verdictsLive(symbol) >= MAX_OPEN_PER_SYMBOL ? SKIP_FULL
            : 0;
        if (skip != 0) {
            emit Decided(seq, symbol, skip, log_.blockNumber);
            return;
        }
        positions[seq] = Position(symbol, action, State.Opening, stop, target);
        _live[symbol].push(seq);
        _callback(abi.encodeWithSignature(
            "open(address,uint256,bytes32,uint8,uint256,uint256,uint256,uint256,bytes32,uint256,uint256)",
            address(0), seq, symbol, action, entry, stop, target, size, dossierHash, log_.blockNumber, lastPrice[symbol]
        ));
        emit Decided(seq, symbol, OPEN_REQUESTED, log_.blockNumber);
    }

    /// @dev A swap leaves the pool at one price, and between two swaps the price does not move, so checking each
    ///      swap's end price against the levels misses no touch. A position still opening is skipped: the swap that
    ///      opens it is in the same transaction as the vault's confirmation, which arrives right after.
    function _onSwap(LogRecord calldata log_) internal {
        Market memory m = marketOf[bytes32(log_.topic1)];
        if (m.symbol == bytes32(0)) revert UnexpectedLog();
        (,, uint160 sqrtPriceX96,,,) = abi.decode(log_.data, (int128, int128, uint160, uint128, int24, uint24));
        uint256 price = DexMath.toPrice(sqrtPriceX96, m.baseIsToken0);
        lastPrice[m.symbol] = price;
        uint256[] storage seqs = _live[m.symbol];
        for (uint256 i; i < seqs.length; ++i) {
            uint256 seq = seqs[i];
            Position storage p = positions[seq];
            if (p.state != State.Open) continue;
            uint8 reason = Verdicts.hit(p.side, price, price, p.stop, p.target);
            if (reason == Verdicts.NO_HIT) continue;
            p.state = State.Closing;
            _callback(abi.encodeWithSignature(
                "close(address,uint256,uint8,uint256,uint256)", address(0), seq, reason, price, log_.blockNumber
            ));
            emit Decided(seq, m.symbol, reason == Verdicts.STOP ? CLOSE_AT_STOP : CLOSE_AT_TARGET, log_.blockNumber);
        }
    }

    function _onVault(LogRecord calldata log_) internal {
        uint256 seq = log_.topic1;
        bytes32 symbol = bytes32(log_.topic2);
        if (log_.topic0 == OPENED_TOPIC) {
            Position storage p = positions[seq];
            if (p.state == State.Opening) {
                p.state = State.Open;
                emit Decided(seq, symbol, CONFIRMED_OPEN, log_.blockNumber);
            }
        } else if (log_.topic0 == ORDER_TOPIC) {
            // the vault checked the levels against its pool and holds the asset; from here the order is a position
            if (positions[seq].state == State.None) {
                (uint8 side,, uint256 stop, uint256 target,,) =
                    abi.decode(log_.data, (uint8, uint256, uint256, uint256, address, bool));
                positions[seq] = Position(symbol, side, State.Open, stop, target);
                _live[symbol].push(seq);
                emit Decided(seq, symbol, ORDER_ARMED, log_.blockNumber);
            }
        } else if (
            log_.topic0 == REJECTED_TOPIC || log_.topic0 == CLOSED_TOPIC || log_.topic0 == IGNORED_TOPIC
                || log_.topic0 == CANCELLED_TOPIC
        ) {
            _finish(symbol, seq);
            emit Decided(seq, symbol, FINISHED, log_.blockNumber);
        } else {
            revert UnexpectedLog();
        }
    }

    function _verdictsLive(bytes32 symbol) internal view returns (uint256 n) {
        uint256[] storage seqs = _live[symbol];
        for (uint256 i; i < seqs.length; ++i) {
            if (seqs[i] < ORDER_SEQ_BASE) n++;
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
