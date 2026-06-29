// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";

import { TickMath } from "@v4-core/libraries/TickMath.sol";
import { LiquidityAmounts } from "@v4-periphery/libraries/LiquidityAmounts.sol";

contract V4NegativeTickAlignmentImpactPoC is Test {
    struct Layout {
        int24 alignedCurrentTick;
        int24 lowerTick;
        int24 upperTick;
        int24 belowLower;
        int24 belowUpper;
        int24 aboveLower;
        int24 aboveUpper;
        uint128 belowLiquidity;
        uint128 aboveLiquidity;
    }

    function test_strongImpact_tickSpacing200_createsTwoPercentLiquidityDeadZone() public {
        int24 actualTick = -1;
        int24 tickSpacing = 200;

        uint256 balance0 = 100 ether;
        uint256 balance1 = 100 ether;

        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(actualTick);

        Layout memory bad = _badMigratorLayout(actualTick, tickSpacing, sqrtPriceX96, balance0, balance1);
        Layout memory good = _correctFloorLayout(actualTick, tickSpacing, sqrtPriceX96, balance0, balance1);

        emit log_string("========== MIGRATION INPUT ==========");
        emit log_named_int("actualTick", actualTick);
        emit log_named_int("tickSpacing", tickSpacing);
        emit log_named_uint("balance0", balance0);
        emit log_named_uint("balance1", balance1);

        emit log_string("========== BAD MIGRATOR LAYOUT ==========");
        emit log_named_int("badAlignedCurrentTick", bad.alignedCurrentTick);
        emit log_named_int("badBelowLower", bad.belowLower);
        emit log_named_int("badBelowUpper", bad.belowUpper);
        emit log_named_int("badAboveLower", bad.aboveLower);
        emit log_named_int("badAboveUpper", bad.aboveUpper);
        emit log_named_uint("badBelowLiquidity", bad.belowLiquidity);
        emit log_named_uint("badAboveLiquidity", bad.aboveLiquidity);

        emit log_string("========== CORRECT FLOOR LAYOUT ==========");
        emit log_named_int("goodAlignedCurrentTick", good.alignedCurrentTick);
        emit log_named_int("goodBelowLower", good.belowLower);
        emit log_named_int("goodBelowUpper", good.belowUpper);
        emit log_named_int("goodAboveLower", good.aboveLower);
        emit log_named_int("goodAboveUpper", good.aboveUpper);
        emit log_named_uint("goodBelowLiquidity", good.belowLiquidity);
        emit log_named_uint("goodAboveLiquidity", good.aboveLiquidity);

        // Core bug:
        // Solidity truncates -1 / 200 to 0.
        // Correct floor-aligned tick is -200.
        assertEq(bad.alignedCurrentTick, 0);
        assertEq(good.alignedCurrentTick, -200);

        // Core impact:
        // Bad upper liquidity starts at +200.
        // Correct upper liquidity starts at 0.
        assertEq(bad.aboveLower, 200);
        assertEq(good.aboveLower, 0);

        // Both layouts compute nonzero upper liquidity,
        // but the bad layout places it 200 ticks too high.
        assertGt(bad.aboveLiquidity, 0);
        assertGt(good.aboveLiquidity, 0);

        uint256 deadZoneBps = _approxPriceMoveBps(uint24(uint24(tickSpacing)));

        emit log_string("========== IMPACT ==========");
        emit log_named_uint("deadZoneTicks", uint24(tickSpacing));
        emit log_named_uint("approxDeadZoneBps", deadZoneBps);

        // At ticks 0..199, the correct layout has active upper-side liquidity.
        // The bad migrator layout has no upper-side liquidity yet.
        for (uint256 i; i < uint24(tickSpacing); ++i) {
            int24 postMigrationTick = int24(int256(i));

            bool badActive = _isActive(bad.aboveLower, bad.aboveUpper, postMigrationTick);
            bool goodActive = _isActive(good.aboveLower, good.aboveUpper, postMigrationTick);

            assertFalse(badActive, "bad layout should have no upper liquidity in dead zone");
            assertTrue(goodActive, "correct layout should have upper liquidity immediately from tick 0");
        }

        // At exactly tick 200, bad liquidity finally becomes active.
        assertTrue(_isActive(bad.aboveLower, bad.aboveUpper, 200));
    }

    function test_spacing60_stillCreatesFullTickSpacingDeadZone() public {
        int24 actualTick = -1;
        int24 tickSpacing = 60;

        uint256 balance0 = 100 ether;
        uint256 balance1 = 100 ether;

        uint160 sqrtPriceX96 = TickMath.getSqrtPriceAtTick(actualTick);

        Layout memory bad = _badMigratorLayout(actualTick, tickSpacing, sqrtPriceX96, balance0, balance1);
        Layout memory good = _correctFloorLayout(actualTick, tickSpacing, sqrtPriceX96, balance0, balance1);

        emit log_string("========== SPACING 60 IMPACT ==========");
        emit log_named_int("actualTick", actualTick);
        emit log_named_int("badAlignedCurrentTick", bad.alignedCurrentTick);
        emit log_named_int("goodAlignedCurrentTick", good.alignedCurrentTick);
        emit log_named_int("badAboveLower", bad.aboveLower);
        emit log_named_int("goodAboveLower", good.aboveLower);
        emit log_named_uint("approxDeadZoneBps", _approxPriceMoveBps(uint24(uint24(tickSpacing))));

        assertEq(bad.alignedCurrentTick, 0);
        assertEq(good.alignedCurrentTick, -60);
        assertEq(bad.aboveLower, 60);
        assertEq(good.aboveLower, 0);

        for (uint256 i; i < uint24(tickSpacing); ++i) {
            int24 postMigrationTick = int24(int256(i));

            assertFalse(_isActive(bad.aboveLower, bad.aboveUpper, postMigrationTick));
            assertTrue(_isActive(good.aboveLower, good.aboveUpper, postMigrationTick));
        }
    }

    function test_onlyNegativeNonAlignedTicksAffected() public {
        int24 tickSpacing = 200;

        int24 negativeNonAligned = -1;
        int24 negativeAligned = -200;
        int24 positiveNonAligned = 1;

        assertEq(_badAlign(negativeNonAligned, tickSpacing), 0);
        assertEq(_floorAlign(negativeNonAligned, tickSpacing), -200);

        assertEq(_badAlign(negativeAligned, tickSpacing), -200);
        assertEq(_floorAlign(negativeAligned, tickSpacing), -200);

        // Positive tick truncation and floor alignment are same.
        assertEq(_badAlign(positiveNonAligned, tickSpacing), 0);
        assertEq(_floorAlign(positiveNonAligned, tickSpacing), 0);
    }

    function _badMigratorLayout(
        int24 actualTick,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        uint256 balance0,
        uint256 balance1
    ) internal pure returns (Layout memory l) {
        l.alignedCurrentTick = _badAlign(actualTick, tickSpacing);
        l.lowerTick = TickMath.minUsableTick(tickSpacing);
        l.upperTick = TickMath.maxUsableTick(tickSpacing);

        l.belowLower = l.lowerTick;
        l.belowUpper = l.alignedCurrentTick - tickSpacing;

        l.aboveLower = l.alignedCurrentTick + tickSpacing;
        l.aboveUpper = l.upperTick;

        l.belowLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(l.belowLower),
            TickMath.getSqrtPriceAtTick(l.belowUpper),
            0,
            balance1 == 0 ? 0 : balance1 - 1
        );

        l.aboveLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(l.aboveLower),
            TickMath.getSqrtPriceAtTick(l.aboveUpper),
            balance0 == 0 ? 0 : balance0 - 1,
            0
        );
    }

    function _correctFloorLayout(
        int24 actualTick,
        int24 tickSpacing,
        uint160 sqrtPriceX96,
        uint256 balance0,
        uint256 balance1
    ) internal pure returns (Layout memory l) {
        l.alignedCurrentTick = _floorAlign(actualTick, tickSpacing);
        l.lowerTick = TickMath.minUsableTick(tickSpacing);
        l.upperTick = TickMath.maxUsableTick(tickSpacing);

        l.belowLower = l.lowerTick;
        l.belowUpper = l.alignedCurrentTick - tickSpacing;

        l.aboveLower = l.alignedCurrentTick + tickSpacing;
        l.aboveUpper = l.upperTick;

        l.belowLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(l.belowLower),
            TickMath.getSqrtPriceAtTick(l.belowUpper),
            0,
            balance1 == 0 ? 0 : balance1 - 1
        );

        l.aboveLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(l.aboveLower),
            TickMath.getSqrtPriceAtTick(l.aboveUpper),
            balance0 == 0 ? 0 : balance0 - 1,
            0
        );
    }

    function _badAlign(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        // Exact dangerous pattern used by the migrator.
        return tick / tickSpacing * tickSpacing;
    }

    function _floorAlign(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        if (tick >= 0) {
            return tick / tickSpacing * tickSpacing;
        }

        return (tick - tickSpacing + 1) / tickSpacing * tickSpacing;
    }

    function _isActive(int24 lower, int24 upper, int24 tick) internal pure returns (bool) {
        return tick >= lower && tick < upper;
    }

    function _approxPriceMoveBps(uint24 ticks) internal pure returns (uint256 bps) {
        // Approx price move for 1.0001^ticks, returned in basis points.
        uint256 ratio = 1e18;

        for (uint256 i; i < ticks; ++i) {
            ratio = ratio * 10_001 / 10_000;
        }

        bps = (ratio - 1e18) / 1e14;
    }
}
