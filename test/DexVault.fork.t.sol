// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { DexVault } from "../src/DexVault.sol";
import { Verdicts } from "../src/Verdicts.sol";
import { DexMath } from "../src/dex/DexMath.sol";
import { PoolMirror } from "../src/dex/PoolMirror.sol";
import { TestToken } from "../src/dex/TestToken.sol";
import { IPoolManager, PoolKey } from "../src/dex/UniswapV4.sol";

/// @title DexVault against the real Uniswap v4 PoolManager on Unichain Sepolia (a fork).
/// @notice `DEX_FORK=1 forge test --match-path test/DexVault.fork.t.sol`; without DEX_FORK every test is skipped,
///         so a plain `forge test` needs no network.
contract DexVaultForkTest is Test {
    IPoolManager internal constant PM = IPoolManager(0x00B036B58a818B1BC34d502D3fE730Db729e62AC);
    bytes32 internal constant BTC = "BTCUSDT";
    int24 internal constant FULL = 887_270; // the widest range on a tick spacing of 10
    uint256 internal constant FORK_BLOCK = 68_059_881; // 2026-11-17; the test deploys its own tokens and pools

    bool internal forked;
    address internal proxy = makeAddr("proxy");
    address internal reactive = makeAddr("reactive");
    TestToken internal usd;
    TestToken internal btc;
    PoolMirror internal mirror;
    DexVault internal vault;
    PoolKey internal key;
    bool internal baseIsToken0;

    function setUp() public {
        forked = vm.envOr("DEX_FORK", false);
        if (!forked) return;
        // a pinned block: the RPC answers are cached on disk, so reruns (and mutants) are fast and deterministic
        vm.createSelectFork("unichain_sepolia", FORK_BLOCK);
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
        mirror.seed(key, -FULL, FULL, 1e15); // about 39,000 tBTC and 2.5 billion tUSD at 65,000
        vault = new DexVault(IPayable(payable(proxy)), reactive, PM, address(usd), 50);
        vault.setMarket(BTC, key);
        usd.mint(address(vault), 10_000_000e8);
        btc.mint(address(vault), 100e8);
    }

    modifier onFork() {
        if (!forked) vm.skip(true);
        _;
    }

    function _price() internal view returns (uint256) {
        return DexMath.toPrice(DexMath.sqrtPriceOf(PM, key), baseIsToken0);
    }

    function _open(uint256 seq, uint8 side, uint256 stop, uint256 target, uint256 size, uint256 mark) internal {
        vm.prank(proxy);
        vault.open(reactive, seq, BTC, side, 65_000e8, stop, target, size, keccak256("dossier"), 1, mark);
    }

    function _close(uint256 seq, uint8 reason, uint256 trigger) internal {
        vm.prank(proxy);
        vault.close(reactive, seq, reason, trigger, 2);
    }

    function test_mirrorMovesThePoolToTheExchangePrice() public onFork {
        assertApproxEqAbs(_price(), 65_000e8, 1e4); // initialized at Binance's price
        mirror.align(key, DexMath.toSqrtPrice(65_432_10000000, baseIsToken0));
        assertApproxEqAbs(_price(), 65_432_10000000, 1e4);
        mirror.align(key, DexMath.toSqrtPrice(64_100e8, baseIsToken0));
        assertApproxEqAbs(_price(), 64_100e8, 1e4);
    }

    function test_longBuysOnOpenAndSellsAtTarget() public onFork {
        _open(1, Verdicts.LONG, 64_000e8, 66_000e8, 0.2e8, 65_000e8);
        (,,,,,,, uint256 size, uint256 paid,,) = vault.positions(1);
        assertEq(size, 0.2e8, "exact output: the whole size");
        assertApproxEqRel(paid, 13_000e8, 0.002e18, "about 0.2 x 65,000 plus the 0.05% fee");
        assertEq(btc.balanceOf(address(vault)), 100e8 + 0.2e8);

        mirror.align(key, DexMath.toSqrtPrice(66_000e8, baseIsToken0)); // the market reaches the target
        vm.recordLogs();
        _close(1, Verdicts.TARGET, 66_000e8);
        (,, bool closed,,,,,,,,) = vault.positions(1);
        assertTrue(closed);
        int256 pnl = vault.realizedPnl();
        assertGt(pnl, 185e8, "0.2 x 1,000 minus two fees and the pool's impact");
        assertLt(pnl, 200e8);
        assertEq(btc.balanceOf(address(vault)), 100e8, "sold exactly what it bought");
        _assertClosedEvent(1, Verdicts.TARGET, pnl);
    }

    function test_shortSellsOnOpenAndBuysBackAtStop() public onFork {
        _open(2, Verdicts.SHORT, 66_000e8, 64_000e8, 0.2e8, 65_000e8);
        (,,,,,,, uint256 size, uint256 received,,) = vault.positions(2);
        assertEq(size, 0.2e8, "exact input: the whole size sold");
        assertApproxEqRel(received, 13_000e8, 0.002e18);

        mirror.align(key, DexMath.toSqrtPrice(66_000e8, baseIsToken0)); // the market runs to the stop
        _close(2, Verdicts.STOP, 66_000e8);
        int256 pnl = vault.realizedPnl();
        assertLt(pnl, -200e8, "the stop's loss plus the fees");
        assertGt(pnl, -215e8);
        assertEq(btc.balanceOf(address(vault)), 100e8, "bought back exactly what it sold");
    }

    function test_openBeyondTheSlippageCapIsRejectedNotReverted() public onFork {
        mirror.align(key, DexMath.toSqrtPrice(65_500e8, baseIsToken0)); // 0.77% above the mark, cap is 0.5%
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.OpenRejected(3, BTC, 4);
        _open(3, Verdicts.LONG, 64_000e8, 66_000e8, 0.2e8, 65_000e8);
        (, uint8 side,,,,,,,,,) = vault.positions(3);
        assertEq(side, 0, "no position");
    }

    function test_failedCloseIsKeptAndAnyoneCanRetryIt() public onFork {
        _open(4, Verdicts.SHORT, 66_000e8, 64_000e8, 0.2e8, 65_000e8);
        deal(address(usd), address(vault), 0); // nothing left to buy the asset back with
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.CloseFailed(4, BTC, Verdicts.TARGET);
        _close(4, Verdicts.TARGET, 64_000e8);
        (,, bool closed, uint8 pending,,,,,,,) = vault.positions(4);
        assertFalse(closed);
        assertEq(pending, Verdicts.TARGET);

        deal(address(usd), address(vault), 1_000_000e8);
        vm.prank(makeAddr("anyone"));
        vault.retryClose(4);
        (,, closed,,,,,,,,) = vault.positions(4);
        assertTrue(closed);
        vm.expectRevert(DexVault.NothingToRetry.selector);
        vault.retryClose(4);
    }

    function test_rejectsDuplicatesUnknownMarketsAndBadLevels() public onFork {
        _open(5, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 65_000e8);
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.OpenRejected(5, BTC, 1);
        _open(5, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 65_000e8);

        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.OpenRejected(6, "ETHUSDT", 3);
        vm.prank(proxy);
        vault.open(reactive, 6, "ETHUSDT", Verdicts.LONG, 1_800e8, 1_700e8, 1_900e8, 1e8, bytes32(0), 1, 1_800e8);

        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.OpenRejected(7, BTC, 2);
        _open(7, Verdicts.LONG, 66_000e8, 64_000e8, 0.1e8, 65_000e8); // stop above the entry
    }

    function test_onlyTheProxyForOurReactiveContractAndOnlyThePoolManager() public onFork {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), proxy));
        vault.open(reactive, 8, BTC, Verdicts.LONG, 65_000e8, 64_000e8, 66_000e8, 1, bytes32(0), 1, 65_000e8);
        vm.expectRevert(DexVault.NotPoolManager.selector);
        vault.unlockCallback("");
        vm.expectRevert(PoolMirror.NotOwner.selector);
        vm.prank(makeAddr("stranger"));
        mirror.align(key, DexMath.toSqrtPrice(1e8, baseIsToken0));
        vm.expectRevert(DexVault.MarketExists.selector);
        vault.setMarket(BTC, key);
    }

    function test_closeTheVaultCannotMatchIsIgnoredSoTheReactiveContractMovesOn() public onFork {
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.CloseIgnored(9, bytes32(0)); // never opened
        _close(9, Verdicts.STOP, 64_000e8);

        _open(10, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 65_000e8);
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.CloseIgnored(10, BTC); // not a stop nor a target
        _close(10, 3, 64_000e8);
        _close(10, Verdicts.STOP, 64_000e8);
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.CloseIgnored(10, BTC); // already closed
        _close(10, Verdicts.STOP, 64_000e8);
    }

    function test_retryNeedsAFailedClose() public onFork {
        vm.expectRevert(DexVault.NothingToRetry.selector);
        vault.retryClose(11); // unknown
        _open(11, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 65_000e8);
        vm.expectRevert(DexVault.NothingToRetry.selector);
        vault.retryClose(11); // open, no close asked
    }

    function test_aCloseThePoolCanFillOnlyInPartIsUndoneAndKept() public onFork {
        _open(12, Verdicts.SHORT, 66_000e8, 64_000e8, 0.2e8, 65_000e8);
        // the deep liquidity leaves; what stays sits within about 6% of the price and holds about 0.11 tBTC, so the
        // buyback of 0.2 runs out of liquidity at an affordable price: a partial fill, not a failed payment
        mirror.seed(key, -FULL, FULL, -1e15);
        bytes32 slot0 = PM.extsload(keccak256(abi.encodePacked(keccak256(abi.encode(key)), bytes32(uint256(6)))));
        // slot0: sqrtPriceX96 in the low 160 bits, then the tick (24 bits, two's complement)
        // forge-lint: disable-next-line(unsafe-typecast)
        int24 tick = int24(int256(uint256(slot0) >> 160)) / 10 * 10;
        mirror.seed(key, tick - 600, tick + 600, 1e11);
        uint256 usdBefore = usd.balanceOf(address(vault));
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.CloseFailed(12, BTC, Verdicts.TARGET);
        _close(12, Verdicts.TARGET, 64_000e8);
        assertEq(usd.balanceOf(address(vault)), usdBefore, "the partial buyback was undone");
        (,, bool closed,,,,,,,,) = vault.positions(12);
        assertFalse(closed);
    }

    function test_withoutAMarkTheCapComesFromTheEntry() public onFork {
        mirror.align(key, DexMath.toSqrtPrice(65_400e8, baseIsToken0)); // 0.62% above the entry, cap 0.5%
        vm.expectEmit(true, true, false, true, address(vault));
        emit DexVault.OpenRejected(13, BTC, 4);
        _open(13, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 0);
        mirror.align(key, DexMath.toSqrtPrice(65_100e8, baseIsToken0)); // 0.15% above: inside the cap
        _open(14, Verdicts.LONG, 64_000e8, 66_000e8, 0.1e8, 0);
        (,,,,,,, uint256 size,,,) = vault.positions(14);
        assertEq(size, 0.1e8);
    }

    function test_marketsAreTheOwnersOncePerSymbolQuoteOnOneSideAndNoHook() public onFork {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DexVault.NotOwner.selector);
        vault.setMarket("ETHUSDT", key);
        PoolKey memory hooked = key;
        hooked.hooks = address(0xBEEF);
        vm.expectRevert(DexVault.BadMarket.selector);
        vault.setMarket("ETHUSDT", hooked);
        PoolKey memory noQuote = PoolKey(address(btc), address(0xCAFE), 500, 10, address(0));
        vm.expectRevert(DexVault.BadMarket.selector);
        vault.setMarket("ETHUSDT", noQuote);
        PoolKey memory same = PoolKey(address(usd), address(usd), 500, 10, address(0));
        vm.expectRevert(DexVault.BadMarket.selector);
        vault.setMarket("ETHUSDT", same);
        vault.setMarket("ETHUSDT", key); // a valid key is accepted
        assertEq(vault.market("ETHUSDT").base, address(btc));
    }

    function test_constructorsRefuseZeroAddressesAndAFullCap() public onFork {
        // try/catch, not expectRevert: an expected revert on `new` ends the test at the first deployment
        IPayable p = IPayable(payable(proxy));
        bytes4 zero = DexVault.ZeroAddress.selector;
        try new DexVault(p, address(0), PM, address(usd), 50) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new DexVault(p, reactive, IPoolManager(address(0)), address(usd), 50) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new DexVault(p, reactive, PM, address(0), 50) { fail(); } catch (bytes memory e) { assertEq(bytes4(e), zero); }
        try new DexVault(p, reactive, PM, address(usd), 10_000) { fail(); } catch (bytes memory e) {
            assertEq(bytes4(e), DexVault.BadMarket.selector);
        }
        assertEq(new DexVault(p, reactive, PM, address(usd), 9_999).openSlippageBps(), 9_999);
        try new PoolMirror(IPoolManager(address(0))) { fail(); } catch (bytes memory e) {
            assertEq(bytes4(e), PoolMirror.ZeroAddress.selector);
        }
    }

    function test_onlyTheOwnerWithdrawsGasMoneyAndOnlyThePoolManagerCallsBack() public onFork {
        vm.deal(address(vault), 1 ether);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DexVault.NotOwner.selector);
        vault.withdraw(1);
        uint256 before = address(this).balance;
        vault.withdraw(0.5 ether);
        assertEq(address(this).balance, before + 0.5 ether);
        vm.expectRevert(PoolMirror.NotPoolManager.selector);
        mirror.unlockCallback("");
    }

    receive() external payable {}

    function _assertClosedEvent(uint256 seq, uint8 reason, int256 pnl) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("PositionClosed(uint256,bytes32,uint8,uint256,uint256,int256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == topic) {
                assertEq(uint256(logs[i].topics[1]), seq);
                (uint8 r, uint256 exit,, int256 p,,) =
                    abi.decode(logs[i].data, (uint8, uint256, uint256, int256, uint256, uint256));
                assertEq(r, reason);
                assertApproxEqRel(exit, 66_000e8, 0.002e18, "exit at the pool's price");
                assertEq(p, pnl);
                return;
            }
        }
        fail();
    }
}
