// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { LoopSim } from "./LoopSim.sol";
import { Verdicts } from "../src/Verdicts.sol";
import { VerdictBoard } from "../src/VerdictBoard.sol";
import { PriceFeed } from "../src/PriceFeed.sol";
import { PaperVault } from "../src/PaperVault.sol";
import { TallyReactive } from "../src/TallyReactive.sol";

contract TallyLoopTest is LoopSim {
    bytes32 constant ETH = "ETHUSDT";
    bytes32 constant BTC = "BTCUSDT";
    bytes32 constant DOSSIER = keccak256("dossier 841");
    uint256 constant T0 = 1_800_000_000; // a whole minute
    bytes32 constant BINANCE = "binance";

    // Dossier 841 of the Tally Desk ledger: SHORT ETHUSDT, 8-decimal fixed point.
    uint256 constant ENTRY_841 = 208375000000;
    uint256 constant STOP_841 = 210715535600;
    uint256 constant TARGET_841 = 203693928700;
    uint256 constant SIZE_841 = 427252625;

    VerdictBoard board;
    PriceFeed feed;
    TallyReactive reactive;
    PaperVault vault;

    function setUp() public {
        vm.warp(T0);
        _installSystem();
        board = new VerdictBoard(address(this));
        feed = new PriceFeed(address(this));
        reactive = new TallyReactive(CHAIN, DEST, address(board), address(feed));
        simReactive = IReactive(payable(address(reactive)));
        vault = new PaperVault(IPayable(payable(proxy)), address(reactive));
        chainOf[address(vault)] = DEST; // verdicts and prices on Base Sepolia, positions on Unichain Sepolia
        reactive.setVault(address(vault));
    }

    function _short841() internal {
        board.publish(841, ETH, Verdicts.SHORT, ENTRY_841, STOP_841, TARGET_841, SIZE_841, DOSSIER);
        _settle();
    }

    function _long(uint256 seq, bytes32 symbol) internal {
        board.publish(seq, symbol, Verdicts.LONG, 100e8, 95e8, 110e8, 2e8, bytes32(seq));
    }

    /// @dev Reports the next one-minute range of `symbol`, right where the last one ended, and runs the loop.
    function _range(bytes32 symbol, uint256 low, uint256 high) internal {
        uint256 from = feed.coveredUntil(symbol);
        if (from == 0) from = block.timestamp;
        _rangeAt(symbol, low, high, from, from + 60);
    }

    function _rangeAt(bytes32 symbol, uint256 low, uint256 high, uint256 from, uint256 to) internal {
        if (block.timestamp < to) vm.warp(to);
        feed.report(symbol, low, high, (low + high) / 2, from, to, BINANCE);
        _settle();
    }

    function _state(uint256 seq) internal view returns (TallyReactive.State state) {
        (,, state,,,) = reactive.positions(seq);
    }

    function _covered(uint256 seq) internal view returns (uint64 coveredUntil) {
        (,,, coveredUntil,,) = reactive.positions(seq);
    }

    function _decided(uint256 seq, bytes32 symbol, uint8 what) internal view returns (bool) {
        bytes32 topic = keccak256("Decided(uint256,bytes32,uint8,uint256)");
        return _saw(address(reactive), [topic, bytes32(seq), symbol, bytes32(uint256(what))]);
    }

    // ---------------------------------------------------------------- the whole loop

    function test_subscribes_to_the_board_and_the_feed_on_their_chain_and_to_the_vault_on_its_own() public view {
        assertTrue(_system().isSubscribed(CHAIN, address(board), reactive.VERDICT_TOPIC()));
        assertTrue(_system().isSubscribed(CHAIN, address(feed), reactive.PRICE_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.OPENED_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.REJECTED_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.CLOSED_TOPIC()));
        assertTrue(_system().isSubscribed(DEST, address(vault), reactive.IGNORED_TOPIC()));
        assertEq(_system().subscriptionCount(), 6);
    }

    function test_each_source_counts_only_on_its_own_chain() public {
        IReactive.LogRecord memory log_;
        log_.contractAddress = address(board); // the board's address, but on the vault's chain
        log_.chainId = DEST;
        log_.topic0 = reactive.VERDICT_TOPIC();
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
        log_.contractAddress = address(vault); // the vault's address, but on the board's chain
        log_.chainId = CHAIN;
        log_.topic0 = reactive.CLOSED_TOPIC();
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
    }

    function test_a_vault_log_with_an_unknown_topic_is_refused() public {
        _short841();
        IReactive.LogRecord memory log_;
        log_.chainId = DEST;
        log_.contractAddress = address(vault);
        log_.topic0 = uint256(keccak256("Withdrawn(uint256)")); // not one of the four the contract subscribed to
        log_.topic1 = 841;
        log_.topic2 = uint256(ETH);
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open), "an unknown log must not finish a position");
    }

    function test_the_open_carries_the_last_price_the_feed_reported() public {
        _range(ETH, 2080e8, 2090e8); // close 2085
        vm.recordLogs();
        _short841();
        bytes32 opened = keccak256("PositionOpened(uint256,bytes32,uint8,uint256,uint256,uint256,bytes32,uint256,uint256,uint256)");
        bool found;
        for (uint256 i; i < seen.length; ++i) {
            if (seen[i].emitter != address(vault) || seen[i].topics[0] != opened) continue;
            (, , uint256 markAtOpen,,,,,) =
                abi.decode(seen[i].data, (uint8, uint256, uint256, uint256, bytes32, uint256, uint256, uint256));
            assertEq(markAtOpen, 2085e8);
            found = true;
        }
        assertTrue(found, "no PositionOpened");
        assertEq(reactive.lastClose(ETH), 2085e8);
    }

    function test_topics_match_the_events_the_contracts_emit() public {
        board.publish(1, ETH, Verdicts.WATCH, 0, 0, 0, 0, DOSSIER);
        feed.report(ETH, 2000e8, 2000e8, 2000e8, T0, T0 + 60, BINANCE);
        assertEq(uint256(vm.getRecordedLogs()[1].topics[0]), reactive.PRICE_TOPIC());
        _long(2, BTC);
        _settle();
        assertEq(vault.openedCount(), 1, "PositionOpened topic must match for the open to be confirmed");
        assertEq(uint8(_state(2)), uint8(TallyReactive.State.Open));
    }

    function test_a_short_verdict_opens_a_position_that_the_vault_confirms() public {
        _short841();
        (bytes32 symbol, uint8 side, bool closed, uint256 entry,,, uint256 size) = vault.positions(841);
        assertEq(symbol, ETH);
        assertEq(side, Verdicts.SHORT);
        assertFalse(closed);
        assertEq(entry, ENTRY_841);
        assertEq(size, SIZE_841);
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open));
        assertEq(_covered(841), T0, "coverage starts at the open's minute");
        assertEq(reactive.live(ETH).length, 1);
    }

    function test_a_wick_to_the_target_closes_with_the_same_result_as_the_ledger() public {
        _short841();
        _range(ETH, 203600000000, 206000000000); // the minute closes back above the target: the low touched it
        assertEq(vault.closedCount(), 1);
        assertEq(vault.realizedPnl(), 20000000007); // ledger: (2083.75 - 2036.939287) * 4.27252625 = 200.00000007
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.None));
        assertEq(reactive.live(ETH).length, 0);
    }

    function test_a_fast_range_ending_mid_minute_closes_and_the_next_starts_at_that_second() public {
        _short841();
        // the fast watch sends ranges at the touched second, not at a minute boundary: here 1 min 37 s, no touch
        _rangeAt(ETH, 205000000000, 206000000000, T0, T0 + 97);
        assertEq(_covered(841), T0 + 97, "coverage follows the range to the second");
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open));
        _rangeAt(ETH, 203600000000, 205000000000, T0 + 97, T0 + 160); // continues at that second and touches the target
        assertEq(vault.closedCount(), 1);
        assertEq(vault.realizedPnl(), 20000000007, "same result as the ledger");
        assertFalse(_decided(841, ETH, reactive.GAP_IN_COVERAGE()), "no gap between second-precision ranges");
    }

    function test_the_stop_closes_with_the_same_result_as_the_ledger() public {
        _short841();
        _range(ETH, 207000000000, 211000000000);
        assertEq(vault.realizedPnl(), -9999999790); // ledger: (2083.75 - 2107.155356) * 4.27252625 = -99.9999979
    }

    function test_a_range_that_touches_both_levels_closes_at_the_stop_like_the_ledger() public {
        _short841();
        _range(ETH, 203000000000, 211000000000);
        assertEq(vault.realizedPnl(), -9999999790);
    }

    function test_a_long_closes_at_its_stop_when_the_low_falls_through_it() public {
        _long(7, BTC);
        _settle();
        _range(BTC, 94e8, 99e8);
        assertEq(vault.realizedPnl(), -10e8); // (95 - 100) * 2
    }

    function test_a_range_between_the_levels_changes_nothing_but_the_coverage() public {
        _short841();
        uint256 before = callbacksDelivered;
        _range(ETH, 206000000000, 207000000000);
        assertEq(callbacksDelivered, before);
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open));
        assertEq(_covered(841), T0 + 60);
    }

    function test_a_price_from_before_the_open_can_never_close_the_position() public {
        vm.warp(T0 + 290);
        _short841(); // opened at T0 + 290: covered from T0 + 300, the next whole minute
        assertEq(_covered(841), T0 + 300);
        _rangeAt(ETH, 203000000000, 207000000000, T0, T0 + 600); // touches the target, but starts before the open
        assertEq(vault.closedCount(), 0);
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open));
        assertEq(_covered(841), T0 + 300);
        assertTrue(_decided(841, ETH, reactive.SKIP_RANGE_BEFORE_OPEN()));
    }

    function test_the_bridge_splits_ranges_at_an_open_and_only_the_part_after_counts() public {
        vm.warp(T0 + 290);
        _short841();
        _rangeAt(ETH, 203000000000, 207000000000, T0, T0 + 300); // ends where the coverage starts: ignored quietly
        assertEq(uint8(_state(841)), uint8(TallyReactive.State.Open));
        assertFalse(_decided(841, ETH, reactive.SKIP_RANGE_BEFORE_OPEN()));
        _range(ETH, 203600000000, 206000000000); // T0 + 300 to T0 + 360: counts
        assertEq(vault.realizedPnl(), 20000000007);
        assertFalse(_decided(841, ETH, reactive.GAP_IN_COVERAGE()));
    }

    function test_a_gap_in_coverage_is_flagged_on_chain_and_the_range_still_counts() public {
        _short841();
        _rangeAt(ETH, 206000000000, 207000000000, T0 + 600, T0 + 660); // ten minutes nobody reported
        assertTrue(_decided(841, ETH, reactive.GAP_IN_COVERAGE()));
        assertEq(_covered(841), T0 + 660);
        _range(ETH, 203600000000, 206000000000);
        assertEq(vault.closedCount(), 1);
    }

    function test_watch_and_flat_verdicts_open_nothing() public {
        board.publish(1, ETH, Verdicts.WATCH, 0, 0, 0, 0, DOSSIER);
        board.publish(2, ETH, Verdicts.FLAT, 0, 0, 0, 0, DOSSIER);
        _settle();
        assertEq(vault.openedCount(), 0);
        assertEq(callbacksDelivered, 0);
    }

    function test_pause_blocks_new_positions_but_never_a_close() public {
        _long(1, BTC);
        _settle();
        reactive.setPaused(true);
        _long(2, BTC);
        _settle();
        assertEq(vault.openedCount(), 1, "paused: the second verdict must not open");
        _range(BTC, 100e8, 111e8);
        assertEq(vault.closedCount(), 1, "paused: the open position must still close at its target");
        assertEq(vault.realizedPnl(), 20e8);
    }

    function test_open_positions_per_symbol_are_capped() public {
        for (uint256 seq = 1; seq <= 9; ++seq) _long(seq, BTC);
        _settle();
        assertEq(vault.openedCount(), reactive.MAX_OPEN_PER_SYMBOL());
    }

    function test_one_position_costs_four_reactive_transactions_and_two_callbacks() public {
        _long(1, BTC);
        _settle();
        _range(BTC, 100e8, 111e8);
        assertEq(reactsDelivered, 4); // verdict, opened, range, closed
        assertEq(callbacksDelivered, 2); // open, close
    }

    // ---------------------------------------------------------------- the reactive contract's guards

    function test_react_is_for_the_system_contract_only() public {
        IReactive.LogRecord memory log_;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM));
        reactive.react(log_);
    }

    function test_logs_from_unknown_contracts_or_chains_are_refused() public {
        IReactive.LogRecord memory log_;
        log_.chainId = CHAIN;
        log_.contractAddress = makeAddr("impostor");
        log_.topic0 = reactive.VERDICT_TOPIC();
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
        log_.contractAddress = address(board);
        log_.chainId = 1;
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
    }

    function test_unspent_funds_go_back_to_the_owner_only() public {
        vm.deal(address(reactive), 1 ether);
        vm.deal(address(vault), 1 ether);
        address stranger = makeAddr("stranger");
        vm.startPrank(stranger);
        vm.expectRevert(TallyReactive.NotOwner.selector);
        reactive.withdraw(1 ether);
        vm.expectRevert(PaperVault.NotOwner.selector);
        vault.withdraw(1 ether);
        vm.stopPrank();
        uint256 before = address(this).balance;
        reactive.withdraw(0.4 ether);
        vault.withdraw(0.6 ether);
        assertEq(address(this).balance - before, 1 ether);
    }

    receive() external payable {}

    function test_the_vault_is_wired_once_and_by_the_owner_only() public {
        vm.expectRevert(TallyReactive.VaultAlreadySet.selector);
        reactive.setVault(address(1));
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(TallyReactive.NotOwner.selector);
        reactive.setPaused(true);
    }

    // ---------------------------------------------------------------- the vault's guards

    function test_the_vault_takes_calls_from_the_proxy_only() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), proxy));
        vault.close(address(reactive), 1, Verdicts.STOP, 1, 1);
    }

    function test_the_vault_refuses_callbacks_for_another_reactive_contract() public {
        address other = makeAddr("otherReactive");
        vm.prank(proxy);
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, other, address(reactive)));
        vault.close(other, 1, Verdicts.STOP, 1, 1);
    }

    function test_the_vault_reports_instead_of_reverting_on_a_bad_open() public {
        vm.prank(proxy);
        vault.open(address(reactive), 5, ETH, Verdicts.LONG, 100e8, 120e8, 110e8, 1e8, DOSSIER, 1, 0); // stop above entry
        assertEq(vault.openedCount(), 0);
        vm.prank(proxy);
        vault.close(address(reactive), 5, Verdicts.STOP, 1, 1); // nothing open: ignored, no revert
        assertEq(vault.closedCount(), 0);
    }

    // ---------------------------------------------------------------- the board and the feed

    function test_the_board_takes_verdicts_from_the_publisher_only_and_in_order() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(VerdictBoard.NotPublisher.selector);
        board.publish(1, ETH, Verdicts.WATCH, 0, 0, 0, 0, DOSSIER);
        board.publish(5, ETH, Verdicts.WATCH, 0, 0, 0, 0, DOSSIER);
        vm.expectRevert(abi.encodeWithSelector(VerdictBoard.StaleSeq.selector, 5, 5));
        board.publish(5, ETH, Verdicts.WATCH, 0, 0, 0, 0, DOSSIER);
    }

    function test_the_board_refuses_levels_on_the_wrong_side() public {
        vm.expectRevert(VerdictBoard.BadVerdict.selector);
        board.publish(1, ETH, Verdicts.SHORT, 100e8, 95e8, 110e8, 1e8, DOSSIER); // a short's stop must be above
        vm.expectRevert(VerdictBoard.BadVerdict.selector);
        board.publish(1, ETH, Verdicts.LONG, 100e8, 95e8, 110e8, 0, DOSSIER); // no size
    }

    function test_the_feed_takes_well_formed_ranges_that_never_overlap() public {
        feed.report(ETH, 1999e8, 2001e8, 2000e8, T0 - 60, T0, BINANCE);
        assertEq(feed.priceOf(ETH), 2000e8);
        assertEq(feed.coveredUntil(ETH), T0);
        vm.expectRevert(abi.encodeWithSelector(PriceFeed.Overlap.selector, T0, T0 - 30));
        feed.report(ETH, 1999e8, 2001e8, 2000e8, T0 - 30, T0 + 30, BINANCE); // rewinds into the last range
        vm.expectRevert(PriceFeed.BadRange.selector);
        feed.report(ETH, 2001e8, 1999e8, 2000e8, T0, T0 + 60, BINANCE); // low above high
        vm.expectRevert(PriceFeed.BadRange.selector);
        feed.report(ETH, 1999e8, 2001e8, 2002e8, T0, T0 + 60, BINANCE); // close outside the range
        vm.expectRevert(PriceFeed.BadRange.selector);
        feed.report(ETH, 0, 2001e8, 2000e8, T0, T0 + 60, BINANCE); // no price
        vm.expectRevert(PriceFeed.BadRange.selector);
        feed.report(ETH, 1999e8, 2001e8, 2000e8, T0, T0 + 59, BINANCE); // shorter than a minute
        vm.expectRevert(PriceFeed.BadRange.selector);
        feed.report(ETH, 1999e8, 2001e8, 2000e8, T0, T0 + 181, BINANCE); // ends in the future, beyond the clock skew
        feed.report(ETH, 1999e8, 2001e8, 2000e8, T0 + 60, T0 + 120, BINANCE); // a gap is allowed: the reactive flags it
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(PriceFeed.NotReporter.selector);
        feed.report(ETH, 1, 1, 1, T0 + 120, T0 + 180, BINANCE);
    }

    // ---------------------------------------------------------------- found by mutation testing (tools/mutate.py)

    function test_the_decided_event_names_the_level_that_closed_the_position() public {
        _short841();
        _range(ETH, 207000000000, 211000000000);
        assertTrue(_decided(841, ETH, reactive.CLOSE_AT_STOP()));
        assertFalse(_decided(841, ETH, reactive.CLOSE_AT_TARGET()));
    }

    function test_the_close_reports_the_end_of_the_range_that_touched_the_level() public {
        _short841(); // a short's target is touched by the low
        _range(ETH, 203600000000, 206000000000);
        assertEq(_lastTriggerPrice(), 203600000000);
        _long(842, BTC); // a long's target is touched by the high
        _settle();
        _range(BTC, 101e8, 111e8);
        assertEq(_lastTriggerPrice(), 111e8);
    }

    /// @dev The trigger price of the last PositionClosed (data: reason, exit, triggerPrice, pnl, triggerBlock, block).
    function _lastTriggerPrice() internal view returns (uint256 triggerPrice) {
        bytes32 topic = keccak256("PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)");
        for (uint256 i = seen.length; i > 0; --i) {
            if (seen[i - 1].emitter == address(vault) && seen[i - 1].topics[0] == topic) {
                (,, triggerPrice,,,) = abi.decode(seen[i - 1].data, (uint8, uint256, uint256, int256, uint256, uint256));
                return triggerPrice;
            }
        }
        revert("no PositionClosed");
    }

    function test_a_close_callback_delivered_twice_closes_once_and_the_loop_still_finishes() public {
        _short841();
        _range(ETH, 203600000000, 206000000000);
        assertEq(vault.closedCount(), 1);
        vm.prank(proxy); // the network delivers the same callback again
        vault.close(address(reactive), 841, Verdicts.TARGET, 203600000000, block.number);
        _settle(); // the vault's CloseIgnored reaches the reactive contract after the position is gone
        assertEq(vault.closedCount(), 1, "closed once");
        assertEq(vault.realizedPnl(), 20000000007, "counted once");
        assertTrue(_saw(address(vault), [keccak256("CloseIgnored(uint256,bytes32)"), bytes32(uint256(841)), ETH, bytes32(0)]));
        assertEq(uint8(_state(841)), 0, "and nothing is left open on Lasna");
    }

    function test_forged_logs_never_reach_the_price_or_vault_handlers() public {
        IReactive.LogRecord memory log_;
        log_.chainId = CHAIN;
        log_.contractAddress = address(feed); // the feed, but not a PriceRange
        log_.topic0 = uint256(keccak256("Something(uint256)"));
        log_.data = abi.encode(uint256(1), uint256(2), uint256(3), uint256(4), uint256(5), bytes32("binance"));
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
        log_.contractAddress = makeAddr("impostor"); // another contract claiming a position closed
        log_.topic0 = reactive.CLOSED_TOPIC();
        log_.topic1 = 841;
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
        log_.contractAddress = address(vault); // the vault, with an event the loop does not know
        log_.topic0 = uint256(keccak256("Something(uint256)"));
        vm.prank(SYSTEM);
        vm.expectRevert(TallyReactive.UnexpectedLog.selector);
        reactive.react(log_);
    }

    function test_every_contract_refuses_a_zero_address_at_deployment() public {
        // try/catch, not expectRevert: a reverted `new` under expectRevert ends the test before the next check
        bytes4 zero = bytes4(keccak256("ZeroAddress()"));
        try new VerdictBoard(address(0)) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new PriceFeed(address(0)) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new TallyReactive(CHAIN, DEST, address(0), address(feed)) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new TallyReactive(CHAIN, DEST, address(board), address(0)) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new PaperVault(IPayable(payable(proxy)), address(0)) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
    }

    function test_the_board_refuses_unknown_actions_and_half_right_levels() public {
        vm.expectRevert(VerdictBoard.BadVerdict.selector);
        board.publish(1, ETH, 4, 100e8, 95e8, 110e8, 1e8, DOSSIER); // no such action
        vm.expectRevert(VerdictBoard.BadVerdict.selector);
        board.publish(1, ETH, Verdicts.SHORT, 100e8, 99e8, 90e8, 1e8, DOSSIER); // target below, but the stop below too
        vm.expectRevert(VerdictBoard.BadVerdict.selector);
        board.publish(1, ETH, Verdicts.LONG, 100e8, 101e8, 110e8, 1e8, DOSSIER); // target above, but the stop above too
    }
}

/// @notice The candle rule at its edges: a level is touched when the price reaches it exactly, as in the ledger.
contract VerdictsTest is LoopSim {
    function test_levels_must_be_strictly_on_either_side_of_the_entry() public pure {
        assertTrue(Verdicts.levelsOk(Verdicts.LONG, 100, 99, 101));
        assertFalse(Verdicts.levelsOk(Verdicts.LONG, 100, 100, 101), "long stop at the entry");
        assertFalse(Verdicts.levelsOk(Verdicts.LONG, 100, 99, 100), "long target at the entry");
        assertTrue(Verdicts.levelsOk(Verdicts.SHORT, 100, 101, 99));
        assertFalse(Verdicts.levelsOk(Verdicts.SHORT, 100, 100, 99), "short stop at the entry");
        assertFalse(Verdicts.levelsOk(Verdicts.SHORT, 100, 101, 100), "short target at the entry");
        assertFalse(Verdicts.levelsOk(Verdicts.SHORT, 100, 99, 98), "short stop below the entry");
        assertFalse(Verdicts.levelsOk(Verdicts.FLAT, 100, 99, 101));
    }

    function test_a_price_exactly_at_a_level_touches_it() public pure {
        // long: stop 95, target 110; short: stop 110, target 95
        assertEq(Verdicts.hit(Verdicts.LONG, 95, 100, 95, 110), Verdicts.STOP);
        assertEq(Verdicts.hit(Verdicts.LONG, 100, 110, 95, 110), Verdicts.TARGET);
        assertEq(Verdicts.hit(Verdicts.LONG, 96, 109, 95, 110), Verdicts.NO_HIT);
        assertEq(Verdicts.hit(Verdicts.SHORT, 100, 110, 110, 95), Verdicts.STOP);
        assertEq(Verdicts.hit(Verdicts.SHORT, 95, 100, 110, 95), Verdicts.TARGET);
        assertEq(Verdicts.hit(Verdicts.SHORT, 96, 109, 110, 95), Verdicts.NO_HIT);
    }

    function test_the_trigger_price_is_the_end_of_the_range_that_reached_the_level() public pure {
        assertEq(Verdicts.touchedBy(Verdicts.LONG, Verdicts.STOP, 94, 101), 94);
        assertEq(Verdicts.touchedBy(Verdicts.LONG, Verdicts.TARGET, 99, 111), 111);
        assertEq(Verdicts.touchedBy(Verdicts.SHORT, Verdicts.STOP, 99, 111), 111);
        assertEq(Verdicts.touchedBy(Verdicts.SHORT, Verdicts.TARGET, 94, 101), 94);
    }
}
