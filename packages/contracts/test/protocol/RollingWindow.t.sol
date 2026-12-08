// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";

import { RollingWindow } from "../../src/protocol/libraries/RollingWindow.sol";

contract WindowHarness {
    using RollingWindow for RollingWindow.Window;

    RollingWindow.Window internal window;
    uint256 internal immutable length;
    uint256 internal immutable count;

    constructor(uint256 length_, uint256 count_) {
        length = length_;
        count = count_;
    }

    function trySpend(uint256 amount, uint256 cap) external returns (bool) {
        uint256 total = window.roll(length, count);
        if (total + amount > cap) {
            return false;
        }
        window.add(amount, length, count);
        return true;
    }

    function refund(uint256 amount) external returns (bool) {
        window.roll(length, count);
        return window.subtractCurrent(amount, length, count);
    }

    function peek() external view returns (uint256) {
        return window.peek(length, count);
    }

    function rolled() external returns (uint256) {
        return window.roll(length, count);
    }
}

contract RollingWindowTest is Test {
    uint256 internal constant L = RollingWindow.HOUR;
    uint256 internal constant N = RollingWindow.DAY_BUCKETS;
    uint256 internal constant SPAN = (N - 1) * L;

    WindowHarness internal harness;
    uint256[] internal times;
    uint256[] internal amounts;

    function setUp() public {
        vm.warp(1_800_000_000);
        harness = new WindowHarness(L, N);
    }

    function test_spendAcrossMidnightCountsInSameWindow() public {
        vm.warp(1_800_028_799);
        assertTrue(harness.trySpend(100, 100));
        vm.warp(block.timestamp + 2);
        assertFalse(harness.trySpend(1, 100));
    }

    function test_spendFreesUpAfterFullWindow() public {
        assertTrue(harness.trySpend(100, 100));
        vm.warp(block.timestamp + SPAN);
        assertFalse(harness.trySpend(1, 100));
        vm.warp(block.timestamp + L);
        assertTrue(harness.trySpend(100, 100));
    }

    function test_longIdleClearsEverything() public {
        assertTrue(harness.trySpend(70, 100));
        vm.warp(block.timestamp + 400 days);
        assertEq(harness.peek(), 0);
        assertTrue(harness.trySpend(100, 100));
        assertEq(harness.peek(), 100);
    }

    function test_refundOnlyInCurrentBucket() public {
        assertTrue(harness.trySpend(50, 100));
        assertTrue(harness.refund(20));
        assertEq(harness.peek(), 30);
        vm.warp(block.timestamp + L);
        assertFalse(harness.refund(30));
        assertEq(harness.peek(), 30);
    }

    function test_refundCannotExceedBucket() public {
        assertTrue(harness.trySpend(10, 100));
        assertFalse(harness.refund(11));
        assertEq(harness.peek(), 10);
    }

    /// Exactness and the cap bound against a reference model of every accepted spend.
    function testFuzz_matchesReferenceModel(uint32[40] memory gaps, uint64[40] memory sizes)
        public
    {
        uint256 cap = 1_000e6;
        for (uint256 i = 0; i < gaps.length; ++i) {
            vm.warp(block.timestamp + (uint256(gaps[i]) % (3 * L)));
            uint256 amount = uint256(sizes[i]) % (cap / 3) + 1;
            if (harness.trySpend(amount, cap)) {
                times.push(block.timestamp);
                amounts.push(amount);
            }

            uint256 currentIndex = block.timestamp / L;
            uint256 live;
            uint256 lastSpan;
            for (uint256 j = 0; j < times.length; ++j) {
                if (times[j] / L + N > currentIndex) {
                    live += amounts[j];
                }
                if (times[j] + SPAN > block.timestamp) {
                    lastSpan += amounts[j];
                }
            }
            assertEq(harness.peek(), live, "peek is exact");
            assertLe(lastSpan, cap, "any 24h stays under cap");
            assertLe(live, cap, "window total stays under cap");
        }
        assertEq(harness.rolled(), harness.peek(), "roll and peek agree");
    }
}
