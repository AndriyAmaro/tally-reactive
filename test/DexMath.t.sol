// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { DexMath } from "../src/dex/DexMath.sol";

contract DexMathHarness {
    function toSqrtPrice(uint256 price, bool baseIsToken0) external pure returns (uint160) {
        return DexMath.toSqrtPrice(price, baseIsToken0);
    }

    function toPrice(uint160 s, bool baseIsToken0) external pure returns (uint256) {
        return DexMath.toPrice(s, baseIsToken0);
    }
}

contract DexMathTest is Test {
    DexMathHarness internal h = new DexMathHarness();

    /// @dev A price survives the trip to sqrtPriceX96 and back to within one part in 10^7 (plus one unit of floor
    ///      rounding), in both pool orders.
    function test_priceRoundTrip() public view {
        uint256[4] memory prices = [uint256(6_500_000_000_000), 184_585_000_000, 7_300_000_000, 1_000_000];
        for (uint256 i; i < prices.length; ++i) {
            for (uint256 k; k < 2; ++k) {
                bool baseIsToken0 = k == 0;
                uint256 back = h.toPrice(h.toSqrtPrice(prices[i], baseIsToken0), baseIsToken0);
                assertApproxEqAbs(back, prices[i], prices[i] / 1e7 + 1, "round trip");
            }
        }
    }

    /// @dev Higher prices map to higher sqrtPriceX96 when the asset is token0, lower when it is token1.
    function test_orientation() public view {
        assertGt(h.toSqrtPrice(66_000e8, true), h.toSqrtPrice(65_000e8, true));
        assertLt(h.toSqrtPrice(66_000e8, false), h.toSqrtPrice(65_000e8, false));
    }

    /// @dev Equal decimals: a price of 1 (1e8) is sqrtPriceX96 = 2**96 in either order.
    function test_parity() public view {
        assertApproxEqAbs(h.toSqrtPrice(1e8, true), 2 ** 96, 1);
        assertApproxEqAbs(h.toSqrtPrice(1e8, false), 2 ** 96, 1);
        assertEq(h.toPrice(uint160(2 ** 96), true), 1e8);
        assertEq(h.toPrice(uint160(2 ** 96), false), 1e8);
    }

    /// @dev The extremes of the accepted prices stay strictly inside v4's open range, so any of them is a valid limit.
    function test_extremesStayInsideV4Range() public view {
        uint256[2] memory ends = [uint256(1), type(uint64).max];
        for (uint256 i; i < 2; ++i) {
            for (uint256 k; k < 2; ++k) {
                uint160 s = h.toSqrtPrice(ends[i], k == 0);
                assertGt(s, DexMath.MIN_SQRT_PRICE);
                assertLt(s, DexMath.MAX_SQRT_PRICE);
            }
        }
    }

    function test_rejectsZeroAndHugePrices() public {
        vm.expectRevert(DexMath.PriceOutOfRange.selector);
        h.toSqrtPrice(0, true);
        vm.expectRevert(DexMath.PriceOutOfRange.selector);
        h.toSqrtPrice(1 << 64, true);
        vm.expectRevert(DexMath.PriceOutOfRange.selector);
        h.toPrice(1, true);
    }

    function test_splitReadsBothHalves() public pure {
        int256 delta = (int256(-5) << 128) | int256(uint256(uint128(int128(7))));
        (int128 a0, int128 a1) = DexMath.split(delta);
        assertEq(a0, -5);
        assertEq(a1, 7);
        (a0, a1) = DexMath.split((int256(3) << 128) | int256(uint256(uint128(int128(-9)))));
        assertEq(a0, 3);
        assertEq(a1, -9);
    }

    function test_sqrtOfSmallNumbers() public pure {
        uint256[10] memory want = [uint256(0), 1, 1, 1, 2, 2, 2, 2, 2, 3];
        for (uint256 x; x < 10; ++x) {
            assertEq(DexMath.sqrt(x), want[x]);
        }
    }

    function testFuzz_sqrtIsFloor(uint256 x) public pure {
        uint256 y = DexMath.sqrt(x);
        assertLe(y * y, x);
        if (y < type(uint128).max) assertGt((y + 1) * (y + 1), x);
    }
}
