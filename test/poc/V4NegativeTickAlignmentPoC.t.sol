// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";

contract V4NegativeTickAlignmentPoC is Test {
    function badAlign(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        // Same style as V4 migrator:
        // currentTick = currentTick / tickSpacing * tickSpacing;
        return tick / tickSpacing * tickSpacing;
    }

    function correctFloorAlign(int24 tick, int24 tickSpacing) internal pure returns (int24) {
        if (tick >= 0) {
            return tick / tickSpacing * tickSpacing;
        }

        // floor toward negative infinity
        return (tick - tickSpacing + 1) / tickSpacing * tickSpacing;
    }

    function test_negativeTickTruncatesTowardZero() public {
        int24 tickSpacing = 60;

        int24 actualTick = -1;

        int24 bad = badAlign(actualTick, tickSpacing);
        int24 correct = correctFloorAlign(actualTick, tickSpacing);

        emit log_named_int("actualTick", actualTick);
        emit log_named_int("tickSpacing", tickSpacing);
        emit log_named_int("badMigratorAlignedTick", bad);
        emit log_named_int("correctFloorAlignedTick", correct);

        assertEq(bad, 0);
        assertEq(correct, -60);
        assertTrue(bad > actualTick, "bad alignment moves tick upward");
    }

    function test_positionRangesShiftOneBandUpward() public {
        int24 tickSpacing = 60;
        int24 actualTick = -1;

        int24 badCurrent = badAlign(actualTick, tickSpacing);
        int24 goodCurrent = correctFloorAlign(actualTick, tickSpacing);

        int24 badBelowUpper = badCurrent - tickSpacing;
        int24 badAboveLower = badCurrent + tickSpacing;

        int24 goodBelowUpper = goodCurrent - tickSpacing;
        int24 goodAboveLower = goodCurrent + tickSpacing;

        emit log_named_int("actualTick", actualTick);

        emit log_string("========== BAD MIGRATOR RANGES ==========");
        emit log_named_int("badBelowUpper", badBelowUpper);
        emit log_named_int("badAboveLower", badAboveLower);

        emit log_string("========== CORRECT FLOOR RANGES ==========");
        emit log_named_int("goodBelowUpper", goodBelowUpper);
        emit log_named_int("goodAboveLower", goodAboveLower);

        assertEq(badBelowUpper, -60);
        assertEq(badAboveLower, 60);

        assertEq(goodBelowUpper, -120);
        assertEq(goodAboveLower, 0);

        assertGt(badAboveLower, goodAboveLower, "upper migration liquidity starts too high");
    }

    function test_allNegativeNonAlignedTicksAreWrong() public {
        int24 tickSpacing = 60;

        for (int24 tick = -119; tick < 0; tick++) {
            if (tick % tickSpacing == 0) continue;

            int24 bad = badAlign(tick, tickSpacing);
            int24 correct = correctFloorAlign(tick, tickSpacing);

            assertGt(bad, correct, "bad alignment must be above correct floor alignment");
        }
    }
}
