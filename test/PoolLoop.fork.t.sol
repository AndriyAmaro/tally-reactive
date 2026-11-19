// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { LoopSim } from "./LoopSim.sol";
import { Verdicts } from "../src/Verdicts.sol";
import { VerdictBoard } from "../src/VerdictBoard.sol";
import { DexVault } from "../src/DexVault.sol";
import { PoolReactive } from "../src/PoolReactive.sol";
import { DexMath } from "../src/dex/DexMath.sol";
import { PoolMirror } from "../src/dex/PoolMirror.sol";
import { TestToken } from "../src/dex/TestToken.sol";
import { IPoolManager, PoolKey } from "../src/dex/UniswapV4.sol";

/// @title The pool-driven loop against the real Uniswap v4 PoolManager on Unichain Sepolia (a fork).
/// @notice Verdicts on Base Sepolia, the reactive contract on Lasna, the pool and the vault on Unichain: every close
///         here comes from a swap in the pool itself, delivered to react() the way the network delivers it.
///         `DEX_FORK=1 forge test --match-path test/PoolLoop.fork.t.sol`; without DEX_FORK every test is skipped.
contract PoolLoopForkTest is LoopSim {
    IPoolManager internal constant PM = IPoolManager(0x00B036B58a818B1BC34d502D3fE730Db729e62AC);
    bytes32 internal constant BTC = "BTCUSDT";
    int24 internal constant FULL = 887_270; // the widest range on a tick spacing of 10
    uint256 internal constant FORK_BLOCK = 68_059_881; // the same block as DexVault.fork.t.sol, so the RPC cache serves both

    bool internal forked;
    address internal alice = makeAddr("alice");
    TestToken internal usd;
    TestToken internal btc;
    PoolMirror internal mirror;
    VerdictBoard internal board;
    PoolReactive internal reactive;
    DexVault internal vault;
    PoolKey internal key;
    bool internal baseIsToken0;

    function setUp() public {
        forked = vm.envOr("DEX_FORK", false);
        if (!forked) return;
        vm.createSelectFork("unichain_sepolia", FORK_BLOCK);
        _installSystem();
        usd = new TestToken("Test USD", "tUSD");
        btc = new TestToken("Test BTC", "tBTC");
        baseIsToken0 = address(btc) < address(usd);
        key = baseIsToken0
            ? PoolKey(address(btc), address(usd), 500, 10, address(0))
            : PoolKey(address(usd), address(btc), 500, 10, address(0));
        PM.initialize(key, DexMath.toSqrtPrice(65_000e8, baseIsToken0));
        mirror = new PoolMirror(PM);
        usd.mint(address(mirror), 1e30);
        btc.mint(address(mirror), 1e30);
        mirror.seed(key, -FULL, FULL, 1e15);
        board = new VerdictBoard(address(this));
        reactive = new PoolReactive(CHAIN, DEST, address(board), address(PM), address(usd));
        simReactive = IReactive(payable(address(reactive)));
        reactive.addMarket(BTC, key);
        vault = new DexVault(IPayable(payable(proxy)), address(reactive), PM, address(usd), 100);
        vault.setMarket(BTC, key);
        reactive.setVault(address(vault));
        usd.mint(address(vault), 10_000_000e8);
        btc.mint(address(vault), 100e8);
        chainOf[address(PM)] = DEST;
        chainOf[address(vault)] = DEST;
        _settle();
    }

    modifier onFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _align(uint256 price) internal {
        mirror.align(key, DexMath.toSqrtPrice(price, baseIsToken0));
        _settle();
    }

    function _verdict(uint256 seq, uint8 side, uint256 entry, uint256 stop, uint256 target, uint256 size) internal {
        board.publish(seq, BTC, side, entry, stop, target, size, bytes32(seq));
        _settle();
    }

    function _reactiveState(uint256 seq) internal view returns (PoolReactive.State state) {
        (,, state,,) = reactive.positions(seq);
    }

    function _vaultClosed(uint256 seq) internal view returns (bool closed) {
        (,, closed,,,,,,,,) = vault.positions(seq);
    }

    function _armed(uint256 seq) internal view returns (uint256 size, uint256 stop, uint256 target) {
        (,,,,, stop, target, size,,,) = vault.positions(seq);
    }

    function _tryout(uint8 side) internal returns (uint256 seq) {
        vm.prank(alice);
        seq = vault.tryout(BTC, side);
        _settle();
    }

    function test_subscribes_to_the_board_the_pool_and_the_vault_each_on_its_own_chain() public onFork {
        assertTrue(_system().isSubscribed(CHAIN, address(board), reactive.VERDICT_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(PM), reactive.SWAP_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.ORDER_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.CANCELLED_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.CLOSED_TOPIC()));
        assertEq(reactive.poolOf(BTC), keccak256(abi.encode(key)));
    }

    function test_a_short_opens_with_a_swap_and_the_pools_own_swap_through_the_target_closes_it() public onFork {
        _align(65_010e8);
        _verdict(1, Verdicts.SHORT, 65_000e8, 66_000e8, 64_000e8, 1e8);
        assertEq(uint8(_reactiveState(1)), uint8(PoolReactive.State.Open));
        assertEq(vault.openedCount(), 1);
        _align(63_950e8);
        assertTrue(_vaultClosed(1));
        assertEq(uint8(_reactiveState(1)), uint8(PoolReactive.State.None)); // the vault's event finished it
        assertGt(vault.realizedPnl(), 0);
        assertEq(reactive.live(BTC).length, 0);
    }

    function test_a_long_closes_at_its_stop_when_a_swap_leaves_the_pool_below_it() public onFork {
        _align(65_010e8);
        _verdict(1, Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8);
        _align(64_500e8);
        assertFalse(_vaultClosed(1)); // between the levels: nothing
        _align(63_990e8);
        assertTrue(_vaultClosed(1));
        assertLt(vault.realizedPnl(), 0);
    }

    function test_the_open_is_banded_on_the_pools_last_swap_not_on_a_stale_entry() public onFork {
        _align(65_010e8);
        // the verdict's entry is 7% below the pool: banded on the entry the buy could never fill, banded on the
        // pool's last price (what this contract passes as the mark) it fills
        _verdict(1, Verdicts.LONG, 60_500e8, 60_000e8, 70_000e8, 1e8);
        assertApproxEqRel(reactive.lastPrice(BTC), 65_010e8, 1e14);
        assertEq(vault.openedCount(), 1);
    }

    function test_the_swap_that_opens_a_position_cannot_close_it_the_next_swap_can() public onFork {
        _align(63_900e8); // already below the verdict's stop
        _verdict(1, Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8);
        assertEq(vault.openedCount(), 1);
        assertFalse(_vaultClosed(1)); // the open's own swap arrived while the position was still opening
        _align(63_910e8);
        assertTrue(_vaultClosed(1));
    }

    function test_swaps_of_a_pool_it_does_not_follow_are_refused() public onFork {
        IReactive.LogRecord memory r;
        r.chainId = DEST;
        r.contractAddress = address(PM);
        r.topic0 = reactive.SWAP_TOPIC();
        r.topic1 = uint256(keccak256("another pool"));
        r.data = abi.encode(int128(0), int128(0), uint160(1 << 96), uint128(0), int24(0), uint24(500));
        vm.prank(SYSTEM);
        vm.expectRevert(PoolReactive.UnexpectedLog.selector);
        reactive.react(r);
        r.topic1 = uint256(keccak256(abi.encode(key)));
        r.chainId = CHAIN; // the right pool id from the wrong chain
        vm.prank(SYSTEM);
        vm.expectRevert(PoolReactive.UnexpectedLog.selector);
        reactive.react(r);
    }

    function test_anyone_runs_a_loop_with_a_tryout_and_gets_the_swaps_output() public onFork {
        _align(65_000e8);
        uint256 seq = _tryout(Verdicts.LONG);
        assertEq(uint8(_reactiveState(seq)), uint8(PoolReactive.State.Open));
        (uint256 size, uint256 stop, uint256 target) = _armed(seq);
        assertApproxEqRel(size * 65_000e8 / 1e8, 100e8, 1e15); // about 100 tUSD of the asset
        assertEq(stop, 65_000e8 * 9_985 / 10_000);
        assertEq(target, 65_000e8 * 10_015 / 10_000);
        _align(65_110e8);
        assertTrue(_vaultClosed(seq));
        assertApproxEqRel(usd.balanceOf(alice), 100e8, 5e15); // sold at the target, the tUSD is alice's
        assertEq(vault.liveOrders(BTC), 0);
        assertEq(vault.closedCount(), 0); // orders never count as the desk's positions
    }

    function test_a_short_tryout_buys_the_asset_back_at_its_stop() public onFork {
        _align(65_000e8);
        uint256 seq = _tryout(Verdicts.SHORT);
        (uint256 size,,) = _armed(seq);
        _align(65_110e8);
        assertTrue(_vaultClosed(seq));
        assertEq(btc.balanceOf(alice), size); // exactly the amount, bought back
    }

    function test_a_placed_order_sells_the_holders_asset_when_a_swap_reaches_its_stop() public onFork {
        _align(65_000e8);
        btc.mint(alice, 1e8);
        vm.startPrank(alice);
        btc.approve(address(vault), 1e8);
        uint256 seq = vault.place(BTC, 1e8, 64_000e8, 66_000e8);
        vm.stopPrank();
        _settle();
        assertEq(btc.balanceOf(alice), 0);
        uint256 stock = btc.balanceOf(address(vault));
        _align(63_950e8);
        assertTrue(_vaultClosed(seq));
        assertApproxEqRel(usd.balanceOf(alice), 63_950e8, 2e15);
        assertEq(btc.balanceOf(address(vault)), stock - 1e8); // the deposit is what was sold
    }

    function test_a_cancelled_order_returns_the_deposit_and_never_trades() public onFork {
        _align(65_000e8);
        btc.mint(alice, 1e8);
        vm.startPrank(alice);
        btc.approve(address(vault), 1e8);
        uint256 seq = vault.place(BTC, 1e8, 64_000e8, 66_000e8);
        vm.stopPrank();
        vm.prank(makeAddr("bob"));
        vm.expectRevert(DexVault.NotOrderOwner.selector);
        vault.cancel(seq);
        vm.prank(alice);
        vault.cancel(seq);
        _settle();
        assertEq(btc.balanceOf(alice), 1e8);
        assertEq(uint8(_reactiveState(seq)), uint8(PoolReactive.State.None));
        _align(63_950e8);
        assertEq(usd.balanceOf(alice), 0);
        vm.prank(alice);
        vm.expectRevert(DexVault.NotOrderOwner.selector);
        vault.cancel(seq); // not twice
    }

    function test_orders_are_capped_per_symbol_and_never_block_a_verdict() public onFork {
        _align(65_000e8);
        for (uint256 i; i < vault.MAX_ORDERS_PER_SYMBOL(); ++i) _tryout(Verdicts.LONG);
        vm.prank(alice);
        vm.expectRevert(DexVault.OrdersFull.selector);
        vault.tryout(BTC, Verdicts.SHORT);
        _verdict(1, Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8);
        assertEq(vault.openedCount(), 1);
        assertEq(reactive.live(BTC).length, 5);
    }

    function test_an_order_needs_its_levels_on_either_side_of_the_pool() public onFork {
        _align(65_000e8);
        btc.mint(alice, 1e8);
        vm.startPrank(alice);
        btc.approve(address(vault), 1e8);
        vm.expectRevert(DexVault.BadOrder.selector);
        vault.place(BTC, 1e8, 65_100e8, 66_000e8); // stop above the market
        vm.expectRevert(DexVault.BadOrder.selector);
        vault.place(BTC, 0, 64_000e8, 66_000e8);
        vm.expectRevert(DexVault.BadOrder.selector);
        vault.place("ETHUSDT", 1e8, 64_000e8, 66_000e8); // no market
        vm.expectRevert(DexVault.BadOrder.selector);
        vault.tryout(BTC, Verdicts.WATCH);
        vm.stopPrank();
    }

    function test_a_verdict_seq_in_the_order_range_is_never_opened() public onFork {
        _align(65_000e8);
        _verdict(reactive.ORDER_SEQ_BASE(), Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8);
        assertEq(callbacksDelivered, 0); // skipped on Lasna, never sent to the vault
        assertEq(vault.openedCount(), 0);
        assertEq(reactive.live(BTC).length, 0);
    }

    function test_markets_are_added_once_by_the_owner_and_only_without_a_hook() public onFork {
        vm.prank(alice);
        vm.expectRevert(PoolReactive.NotOwner.selector);
        reactive.addMarket("ETHUSDT", key);
        vm.expectRevert(PoolReactive.MarketExists.selector);
        reactive.addMarket(BTC, key);
        vm.expectRevert(PoolReactive.MarketExists.selector);
        reactive.addMarket("ETHUSDT", key); // the same pool under another name
        PoolKey memory hooked = key;
        hooked.hooks = address(1);
        vm.expectRevert(PoolReactive.BadMarket.selector);
        reactive.addMarket("ETHUSDT", hooked);
    }

    function test_react_is_for_the_system_contract_only() public onFork {
        IReactive.LogRecord memory r;
        vm.expectRevert();
        reactive.react(r);
    }

    bytes32 internal constant DECIDED = keccak256("Decided(uint256,bytes32,uint8,uint256)");

    function _log(uint256 chainId, address from, uint256 topic0, uint256 topic1, uint256 topic2, bytes memory data)
        internal
        pure
        returns (IReactive.LogRecord memory r)
    {
        (r.chainId, r.contractAddress, r.topic0, r.topic1, r.topic2, r.data) = (chainId, from, topic0, topic1, topic2, data);
    }

    function _refused(IReactive.LogRecord memory r) internal {
        vm.prank(SYSTEM);
        vm.expectRevert(PoolReactive.UnexpectedLog.selector);
        reactive.react(r);
    }

    function _decided(uint256 seq, bytes32 symbol, uint8 what) internal view returns (bool) {
        return _saw(address(reactive), [DECIDED, bytes32(seq), symbol, bytes32(uint256(what))]);
    }

    function _refusesZero(address board_, address pm_, address quote_) internal {
        // try/catch, not expectRevert: an expected revert on `new` ends the test at the first one
        try new PoolReactive(CHAIN, DEST, board_, pm_, quote_) {
            revert("deployed with a zero address");
        } catch (bytes memory err) {
            assertEq(bytes4(err), PoolReactive.ZeroAddress.selector);
        }
    }

    function test_needs_a_board_a_pool_manager_and_a_quote_token() public onFork {
        _refusesZero(address(0), address(PM), address(usd));
        _refusesZero(address(board), address(0), address(usd));
        _refusesZero(address(board), address(PM), address(0));
    }

    function test_the_vault_is_wired_once_and_never_to_zero() public onFork {
        vm.expectRevert(PoolReactive.VaultAlreadySet.selector);
        reactive.setVault(address(vault));
        PoolReactive fresh = new PoolReactive(CHAIN, DEST, address(board), address(PM), address(usd));
        vm.expectRevert(PoolReactive.VaultAlreadySet.selector);
        fresh.setVault(address(0));
        vm.prank(alice);
        vm.expectRevert(PoolReactive.NotOwner.selector);
        fresh.setVault(address(vault));
    }

    function test_a_pool_without_the_quote_token_is_not_a_market() public onFork {
        PoolKey memory noQuote = PoolKey(address(btc), address(0xBEEF), 500, 10, address(0));
        if (address(0xBEEF) < address(btc)) noQuote = PoolKey(address(0xBEEF), address(btc), 500, 10, address(0));
        vm.expectRevert(PoolReactive.BadMarket.selector);
        reactive.addMarket("ETHUSDT", noQuote);
    }

    function test_forged_logs_from_the_wrong_contract_or_chain_are_refused() public onFork {
        bytes memory verdict = abi.encode(Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8, bytes32(0));
        _refused(_log(CHAIN, makeAddr("impostor"), reactive.VERDICT_TOPIC(), 1, uint256(BTC), verdict));
        _refused(_log(DEST, address(board), reactive.VERDICT_TOPIC(), 1, uint256(BTC), verdict));
        bytes memory closed = abi.encode(uint8(1), uint256(0), uint256(0), int256(0), uint256(0), uint256(0));
        _refused(_log(DEST, makeAddr("impostor"), reactive.CLOSED_TOPIC(), 1, uint256(BTC), closed));
        _refused(_log(CHAIN, address(vault), reactive.CLOSED_TOPIC(), 1, uint256(BTC), closed));
        _refused(_log(DEST, address(vault), uint256(keccak256("Filled(uint256,bytes32,bool,uint256,uint256,uint256)")), 1, uint256(BTC), ""));
    }

    function test_a_verdict_delivered_twice_opens_once() public onFork {
        _align(65_000e8);
        IReactive.LogRecord memory r = _log(
            CHAIN, address(board), reactive.VERDICT_TOPIC(), 7, uint256(BTC),
            abi.encode(Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8, bytes32(0))
        );
        vm.startPrank(SYSTEM);
        reactive.react(r);
        reactive.react(r);
        vm.stopPrank();
        assertEq(_system().drain().length, 1);
    }

    function test_verdict_positions_are_capped_per_symbol() public onFork {
        _align(65_000e8);
        uint256 cap = reactive.MAX_OPEN_PER_SYMBOL();
        for (uint256 seq = 1; seq <= cap + 1; ++seq) _verdict(seq, Verdicts.LONG, 65_000e8, 60_000e8, 70_000e8, 1e6);
        assertEq(vault.openedCount(), cap);
        assertTrue(_decided(cap + 1, BTC, reactive.SKIP_FULL()));
    }

    function test_each_close_is_traced_on_lasna_with_its_reason() public onFork {
        _align(65_010e8);
        _verdict(1, Verdicts.SHORT, 65_000e8, 66_000e8, 64_000e8, 1e8);
        _verdict(2, Verdicts.LONG, 65_000e8, 64_500e8, 67_000e8, 1e8);
        _align(63_900e8); // the short's target and the long's stop, in one swap
        assertTrue(_decided(1, BTC, reactive.CLOSE_AT_TARGET()));
        assertTrue(_decided(2, BTC, reactive.CLOSE_AT_STOP()));
        assertTrue(_decided(1, BTC, reactive.FINISHED()));
    }

    function test_an_open_the_vault_rejects_is_finished_not_left_opening() public onFork {
        _verdict(1, Verdicts.LONG, 1_800e8, 1_700e8, 1_900e8, 1e8); // ETHUSDT has no market in this vault
        board.publish(2, "ETHUSDT", Verdicts.LONG, 1_800e8, 1_700e8, 1_900e8, 1e8, bytes32(0));
        _settle();
        assertTrue(_decided(2, "ETHUSDT", reactive.FINISHED()));
        assertEq(reactive.live("ETHUSDT").length, 0);
    }

    function test_an_order_finished_twice_is_harmless() public onFork {
        _align(65_000e8);
        uint256 seq = _tryout(Verdicts.LONG);
        vm.prank(alice);
        vault.cancel(seq);
        _settle(); // OrderCancelled finishes it
        IReactive.LogRecord memory ignored = _log(DEST, address(vault), reactive.IGNORED_TOPIC(), seq, uint256(BTC), "");
        vm.prank(SYSTEM); // a close the vault ignored, arriving after: nothing left to finish, and no revert
        reactive.react(ignored);
        assertEq(reactive.live(BTC).length, 0);
    }

    function test_the_vault_refuses_a_verdict_seq_in_the_order_range() public onFork {
        _align(65_000e8);
        uint256 base = vault.ORDER_SEQ_BASE();
        vm.prank(proxy);
        vault.open(address(reactive), base, BTC, Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1e8, bytes32(0), 1, 0);
        assertEq(vault.openedCount(), 0);
        uint256 seq = _tryout(Verdicts.LONG);
        assertGt(seq, base); // orders are numbered above it
    }

    function test_a_tryout_needs_a_market() public onFork {
        vm.prank(alice);
        vm.expectRevert(DexVault.BadOrder.selector);
        vault.tryout("ETHUSDT", Verdicts.LONG);
    }
}
