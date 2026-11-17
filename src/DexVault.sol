// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { Verdicts } from "./Verdicts.sol";
import { DexMath } from "./dex/DexMath.sol";
import { IPoolManager, IUnlockCallback, PoolKey, SwapParams } from "./dex/UniswapV4.sol";

/// @title DexVault
/// @notice Executes the reactive contract's decisions as real positions in Uniswap v4 pools: the same callbacks and
///         events as PaperVault, so the same reactive contract drives it, but every open and close is a swap.
///         A LONG opens by buying `size` of the asset with the quote token and closes by selling it; a SHORT opens by
///         selling `size` from the vault's stock and closes by buying it back. The result is the quote the two swaps
///         left behind. An open may fill only within `openSlippageBps` of the mark at the verdict (an entry can be
///         skipped); a close fills at the market (an exit must happen), and a close that cannot fill whole is
///         reported and can be retried by anyone. Business problems never revert: they are events, so the reactive
///         contract always learns the outcome.
contract DexVault is AbstractCallback, IUnlockCallback {
    struct Market {
        PoolKey key;
        address base;
        bool baseIsToken0;
    }

    struct Position {
        bytes32 symbol;
        uint8 side;
        bool closed;
        uint8 closeReason; // set when a close could not fill, so anyone can retry it
        uint256 entry;
        uint256 stop;
        uint256 target;
        uint256 size; // the asset the open swap actually filled, 8 decimals
        uint256 quoteAtOpen; // the quote the open swap paid (long) or received (short)
        uint256 triggerPrice;
        uint256 triggerBlock;
    }

    // The four events the reactive contract follows, with PaperVault's exact signatures.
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
    // What the pool actually did.
    event Filled(uint256 indexed seq, bytes32 indexed symbol, bool opening, uint256 base, uint256 quote, uint256 price);
    event CloseFailed(uint256 indexed seq, bytes32 indexed symbol, uint8 reason);
    event MarketSet(bytes32 indexed symbol, address base, bytes32 poolId);

    error NotOwner();
    error ZeroAddress();
    error NotPoolManager();
    error MarketExists();
    error BadMarket();
    error PartialFill();
    error NothingToRetry();

    uint8 public constant REJECT_DUPLICATE = 1;
    uint8 public constant REJECT_BAD_LEVELS = 2;
    uint8 public constant REJECT_NO_MARKET = 3;
    uint8 public constant REJECT_NO_FILL = 4;

    address public immutable owner;
    IPoolManager public immutable poolManager;
    address public immutable quote;
    uint256 public immutable openSlippageBps;

    mapping(bytes32 => Market) private _markets;
    mapping(uint256 => Position) public positions;
    int256 public realizedPnl;
    uint256 public openedCount;
    uint256 public closedCount;

    constructor(IPayable proxy_, address reactive_, IPoolManager poolManager_, address quote_, uint256 openSlippageBps_)
        payable
        AbstractCallback(proxy_, reactive_)
    {
        if (reactive_ == address(0) || address(poolManager_) == address(0) || quote_ == address(0)) {
            revert ZeroAddress();
        }
        if (openSlippageBps_ >= 10_000) revert BadMarket();
        owner = msg.sender;
        poolManager = poolManager_;
        quote = quote_;
        openSlippageBps = openSlippageBps_;
    }

    /// @notice Names the pool a symbol trades in: the quote token on one side, no hook. Once per symbol, so the
    ///         owner cannot move a market under an open position.
    function setMarket(bytes32 symbol, PoolKey calldata key) external {
        if (msg.sender != owner) revert NotOwner();
        if (_markets[symbol].base != address(0)) revert MarketExists();
        bool baseIsToken0 = key.currency1 == quote;
        if (key.hooks != address(0) || (!baseIsToken0 && key.currency0 != quote) || key.currency0 == key.currency1) {
            revert BadMarket();
        }
        address base = baseIsToken0 ? key.currency0 : key.currency1;
        _markets[symbol] = Market(key, base, baseIsToken0);
        emit MarketSet(symbol, base, keccak256(abi.encode(key)));
    }

    function market(bytes32 symbol) external view returns (Market memory) {
        return _markets[symbol];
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
        if (positions[seq].side != 0) return _reject(seq, symbol, REJECT_DUPLICATE);
        if (size == 0 || !Verdicts.levelsOk(side, entry, stop, target)) return _reject(seq, symbol, REJECT_BAD_LEVELS);
        Market memory m = _markets[symbol];
        if (m.base == address(0)) return _reject(seq, symbol, REJECT_NO_MARKET);

        bool long = side == Verdicts.LONG;
        uint256 ref = markAtOpen != 0 ? markAtOpen : entry;
        uint256 cap = long ? ref * (10_000 + openSlippageBps) / 10_000 : ref * (10_000 - openSlippageBps) / 10_000;
        (bool ok, uint256 base, uint256 quoteAmount) = _swap(m, long, size, DexMath.toSqrtPrice(cap, m.baseIsToken0), false);
        if (!ok || base == 0) return _reject(seq, symbol, REJECT_NO_FILL);

        positions[seq] = Position(symbol, side, false, 0, entry, stop, target, base, quoteAmount, 0, 0);
        openedCount++;
        emit Filled(seq, symbol, true, base, quoteAmount, quoteAmount * DexMath.SCALE / base);
        emit PositionOpened(
            seq, symbol, side, entry, markAtOpen, base, dossierHash, verdictBlock, block.number, block.timestamp
        );
    }

    function close(address reactive_, uint256 seq, uint8 reason, uint256 triggerPrice, uint256 triggerBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        Position storage p = positions[seq];
        // a close that failed earlier is simply tried again: ignoring it would make the reactive contract forget it
        if (p.side == 0 || p.closed || (reason != Verdicts.STOP && reason != Verdicts.TARGET)) {
            emit CloseIgnored(seq, p.symbol);
            return;
        }
        p.triggerPrice = triggerPrice;
        p.triggerBlock = triggerBlock;
        _close(seq, p, reason);
    }

    /// @notice Retries a close the reactive contract decided but the pool could not fill; anyone may call it.
    function retryClose(uint256 seq) external {
        Position storage p = positions[seq];
        if (p.closed || p.closeReason == 0) revert NothingToRetry();
        _close(seq, p, p.closeReason);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, SwapParams memory params, bool whole) = abi.decode(data, (PoolKey, SwapParams, bool));
        int256 delta = poolManager.swap(key, params, "");
        (int128 amount0, int128 amount1) = DexMath.split(delta);
        if (whole) {
            // the specified side is the input of an exact-input swap, the output of an exact-output one
            int128 specified = (params.amountSpecified < 0) == params.zeroForOne ? amount0 : amount1;
            int256 want = params.amountSpecified < 0 ? -params.amountSpecified : params.amountSpecified;
            // forge-lint: disable-next-line(unsafe-typecast)
            if (DexMath.abs(specified) != uint256(want)) revert PartialFill();
        }
        DexMath.settle(poolManager, key.currency0, amount0);
        DexMath.settle(poolManager, key.currency1, amount1);
        return abi.encode(delta);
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

    function _close(uint256 seq, Position storage p, uint8 reason) internal {
        Market memory m = _markets[p.symbol];
        bool long = p.side == Verdicts.LONG;
        // a long sells what it bought, a short buys back what it sold: whole, at the market
        (bool ok, uint256 base, uint256 quoteAmount) = _swap(m, !long, p.size, 0, true);
        if (!ok) {
            p.closeReason = reason;
            emit CloseFailed(seq, p.symbol, reason);
            return;
        }
        p.closed = true;
        p.closeReason = 0;
        // amounts are token balances far below 2**255, so the casts are lossless
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 result = long ? int256(quoteAmount) - int256(p.quoteAtOpen) : int256(p.quoteAtOpen) - int256(quoteAmount);
        realizedPnl += result;
        closedCount++;
        uint256 price = quoteAmount * DexMath.SCALE / base;
        emit Filled(seq, p.symbol, false, base, quoteAmount, price);
        emit PositionClosed(seq, p.symbol, reason, price, p.triggerPrice, result, p.triggerBlock, block.number);
    }

    /// @dev Buys (`buyBase`) or sells `amount` of the market's asset. A zero `limit` means the market price; `whole`
    ///      makes a partial fill undo the swap. Returns false, without reverting, when the pool refuses.
    function _swap(Market memory m, bool buyBase, uint256 amount, uint160 limit, bool whole)
        internal
        returns (bool ok, uint256 base, uint256 quoteAmount)
    {
        // selling token0 moves the pool's price (token1 per token0) down
        bool zeroForOne = buyBase != m.baseIsToken0;
        if (limit == 0) limit = zeroForOne ? DexMath.MIN_SQRT_PRICE + 1 : DexMath.MAX_SQRT_PRICE - 1;
        // buying is exact output (the asset), selling exact input (the asset); amounts fit in int128 by far
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 specified = buyBase ? int256(amount) : -int256(amount);
        try poolManager.unlock(abi.encode(m.key, SwapParams(zeroForOne, specified, limit), whole)) returns (
            bytes memory result
        ) {
            (int128 amount0, int128 amount1) = DexMath.split(abi.decode(result, (int256)));
            (int128 b, int128 q) = m.baseIsToken0 ? (amount0, amount1) : (amount1, amount0);
            return (true, DexMath.abs(b), DexMath.abs(q));
        } catch {
            return (false, 0, 0);
        }
    }

    function _reject(uint256 seq, bytes32 symbol, uint8 reason) internal {
        emit OpenRejected(seq, symbol, reason);
    }
}
