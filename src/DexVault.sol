// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { Verdicts } from "./Verdicts.sol";
import { DexMath } from "./dex/DexMath.sol";
import { IERC20Minimal, IPoolManager, IUnlockCallback, PoolKey, SwapParams } from "./dex/UniswapV4.sol";

/// @title DexVault
/// @notice Executes the reactive contract's decisions as real positions in Uniswap v4 pools: the same callbacks and
///         events as PaperVault, so the same reactive contract drives it, but every open and close is a swap.
///         A LONG opens by buying `size` of the asset with the quote token and closes by selling it; a SHORT opens by
///         selling `size` from the vault's stock and closes by buying it back. The result is the quote the two swaps
///         left behind. An open may fill only within `openSlippageBps` of the mark at the verdict (an entry can be
///         skipped); a close fills at the market (an exit must happen), and a close that cannot fill whole is
///         reported and can be retried by anyone. Business problems never revert: they are events, so the reactive
///         contract always learns the outcome.
///         Anyone can also arm an order: a stop and a target on an asset they deposit (`place`), or on a small amount
///         of the vault's own test stock (`tryout`). The reactive contract closes an order like a position, and the
///         swap's output goes to the order's owner.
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

    struct Order {
        address owner;
        bool funded; // the owner deposited the asset; a tryout trades the vault's own test stock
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
    // Orders, which the reactive contract follows too: `side` LONG sells `amount` of the asset at a level, SHORT
    // buys it back; `entry` in Position is the pool's price when the order was armed.
    event OrderPlaced(
        uint256 indexed seq,
        bytes32 indexed symbol,
        uint8 side,
        uint256 amount,
        uint256 stop,
        uint256 target,
        address owner,
        bool funded
    );
    event OrderCancelled(uint256 indexed seq, bytes32 indexed symbol);

    error NotOwner();
    error ZeroAddress();
    error NotPoolManager();
    error MarketExists();
    error BadMarket();
    error PartialFill();
    error NothingToRetry();
    error BadOrder();
    error OrdersFull();
    error NotOrderOwner();

    uint8 public constant REJECT_DUPLICATE = 1;
    uint8 public constant REJECT_BAD_LEVELS = 2;
    uint8 public constant REJECT_NO_MARKET = 3;
    uint8 public constant REJECT_NO_FILL = 4;

    uint256 public constant ORDER_SEQ_BASE = 1 << 128; // orders and verdicts never share a seq
    uint256 public constant MAX_ORDERS_PER_SYMBOL = 4; // bounds the loop each pool swap runs on the reactive side
    uint256 public constant TRYOUT_QUOTE = 100e8; // a tryout trades about 100 tUSD of the asset
    uint256 public constant TRYOUT_BPS = 15; // with its stop and target this far either side of the pool's price

    address public immutable owner;
    IPoolManager public immutable poolManager;
    address public immutable quote;
    uint256 public immutable openSlippageBps;

    mapping(bytes32 => Market) private _markets;
    mapping(uint256 => Position) public positions;
    int256 public realizedPnl;
    uint256 public openedCount;
    uint256 public closedCount;
    mapping(uint256 => Order) public orders;
    mapping(bytes32 => uint256) public liveOrders;
    uint256 public orderCount;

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
        if (positions[seq].side != 0 || seq >= ORDER_SEQ_BASE) return _reject(seq, symbol, REJECT_DUPLICATE);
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

    /// @notice Arms a stop and a target on `amount` of an asset you hold: you deposit it, and when a swap leaves the
    ///         pool at either level the reactive contract has the vault sell it, and the tUSD goes to you.
    function place(bytes32 symbol, uint256 amount, uint256 stop, uint256 target) external returns (uint256) {
        Market memory m = _markets[symbol];
        if (m.base == address(0)) revert BadOrder();
        uint256 price = DexMath.toPrice(DexMath.sqrtPriceOf(poolManager, m.key), m.baseIsToken0);
        uint256 seq = _arm(symbol, Verdicts.LONG, amount, stop, target, price, true);
        if (!IERC20Minimal(m.base).transferFrom(msg.sender, address(this), amount)) revert DexMath.TransferFailed();
        return seq;
    }

    /// @notice Lets anyone run the loop on the vault's own test stock: about TRYOUT_QUOTE of the asset, stop and
    ///         target TRYOUT_BPS either side of the pool's price. A LONG sells the asset at a level and you get the
    ///         tUSD; a SHORT buys it back and you get the asset.
    function tryout(bytes32 symbol, uint8 side) external returns (uint256) {
        Market memory m = _markets[symbol];
        if (m.base == address(0) || !Verdicts.isPosition(side)) revert BadOrder();
        uint256 price = DexMath.toPrice(DexMath.sqrtPriceOf(poolManager, m.key), m.baseIsToken0);
        uint256 down = price * (10_000 - TRYOUT_BPS) / 10_000;
        uint256 up = price * (10_000 + TRYOUT_BPS) / 10_000;
        bool long = side == Verdicts.LONG;
        return _arm(symbol, side, TRYOUT_QUOTE * DexMath.SCALE / price, long ? down : up, long ? up : down, price, false);
    }

    /// @notice Withdraws an order before it trades: a deposit goes back to its owner.
    function cancel(uint256 seq) external {
        Order memory o = orders[seq];
        Position storage p = positions[seq];
        if (o.owner != msg.sender || p.closed) revert NotOrderOwner();
        p.closed = true;
        liveOrders[p.symbol]--;
        if (o.funded && !IERC20Minimal(_markets[p.symbol].base).transfer(msg.sender, p.size)) {
            revert DexMath.TransferFailed();
        }
        emit OrderCancelled(seq, p.symbol);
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
        int256 result;
        address holder = orders[seq].owner;
        if (holder == address(0)) {
            // amounts are token balances far below 2**255, so the casts are lossless
            // forge-lint: disable-next-line(unsafe-typecast)
            result = long ? int256(quoteAmount) - int256(p.quoteAtOpen) : int256(p.quoteAtOpen) - int256(quoteAmount);
            realizedPnl += result;
            closedCount++;
        } else {
            liveOrders[p.symbol]--;
            // the owner gets what the swap bought: tUSD for an asset sold, the asset for a buyback
            (address token, uint256 amount) = long ? (quote, quoteAmount) : (m.base, base);
            if (!IERC20Minimal(token).transfer(holder, amount)) revert DexMath.TransferFailed();
        }
        uint256 price = quoteAmount * DexMath.SCALE / base;
        emit Filled(seq, p.symbol, false, base, quoteAmount, price);
        emit PositionClosed(seq, p.symbol, reason, price, p.triggerPrice, result, p.triggerBlock, block.number);
    }

    function _arm(bytes32 symbol, uint8 side, uint256 amount, uint256 stop, uint256 target, uint256 price, bool funded)
        internal
        returns (uint256 seq)
    {
        if (amount == 0 || !Verdicts.levelsOk(side, price, stop, target)) revert BadOrder();
        if (liveOrders[symbol] >= MAX_ORDERS_PER_SYMBOL) revert OrdersFull();
        liveOrders[symbol]++;
        seq = ORDER_SEQ_BASE + ++orderCount;
        orders[seq] = Order(msg.sender, funded);
        positions[seq] = Position(symbol, side, false, 0, price, stop, target, amount, 0, 0, 0);
        emit OrderPlaced(seq, symbol, side, amount, stop, target, msg.sender, funded);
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
