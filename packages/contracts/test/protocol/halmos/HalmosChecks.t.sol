// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";

import { FeeController } from "../../../src/protocol/FeeController.sol";
import { FeeMath } from "../../../src/protocol/libraries/FeeMath.sol";
import { RollingWindow } from "../../../src/protocol/libraries/RollingWindow.sol";
import { MockFiatToken } from "../ArcanumBase.sol";

contract SymbolicWindow {
    using RollingWindow for RollingWindow.Window;

    RollingWindow.Window internal window;

    function trySpend(uint256 amount, uint256 cap) external returns (bool) {
        uint256 total = window.roll(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        if (total + amount > cap) return false;
        window.add(amount, RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        return true;
    }

    function peek() external view returns (uint256) {
        return window.peek(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
    }
}

/// @notice Symbolic checks run with Halmos (`halmos --contract HalmosChecks`). Each `check_`
///         function must hold for every input, not just sampled ones. Forge ignores them.
contract HalmosChecks is Test {
    uint256 internal constant START = 1_800_000_000;

    /// Runs a real FeeController for the cap and allowance checks below. The ceiling is checked
    /// on FeeMath directly (further down), which keeps the solver queries small.
    function _quote(uint256 bps, uint256 freeAllowance, uint256 maxPerPayment, uint256 amount)
        internal
        returns (uint256 fee)
    {
        MockFiatToken usdc = new MockFiatToken();
        FeeController fees =
            new FeeController(address(this), address(usdc), address(0xFEE), address(0));
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, bps);
        fees.setTokenFee(address(usdc), freeAllowance, maxPerPayment, tiers);
        (fee,) = fees.quote(address(0xA11), address(usdc), amount);
    }

    /// Whatever fee a wallet is quoted, it pays at most 0.3% of the amount. This is the guarantee
    /// that protects users even from a broken fee controller, and it holds for every amount and
    /// every quoted fee.
    function check_walletClampNeverAboveCeiling(uint256 amount, uint256 quoted) public pure {
        uint256 fee = FeeMath.clamp(amount, quoted);
        assert(fee <= quoted);
        assert(fee <= amount * 30 / 10_000);
    }

    /// The fee FeeController computes is never above 0.3% of the amount, for any rate (even one
    /// above the ceiling), allowance, cap and amount below 2^128. FeeController.quote hands its
    /// arithmetic to FeeMath.quote.
    function check_quoteNeverAboveCeiling(
        uint256 amount,
        uint256 free,
        uint256 bps,
        uint256 maxPerPayment
    ) public pure {
        if (amount >= 2 ** 128 || free >= 2 ** 128 || maxPerPayment >= 2 ** 128) {
            return;
        }
        assert(FeeMath.quote(amount, free, bps, maxPerPayment) <= amount * 30 / 10_000);
    }

    /// The fee is never above the per-payment cap.
    function check_feeNeverAbovePaymentCap(
        uint256 bps,
        uint256 freeAllowance,
        uint256 maxPerPayment,
        uint256 amount
    ) public {
        vm.assume(bps <= 30 && maxPerPayment != 0);
        vm.assume(amount < 2 ** 128 && freeAllowance < 2 ** 128 && maxPerPayment < 2 ** 128);
        assert(_quote(bps, freeAllowance, maxPerPayment, amount) <= maxPerPayment);
    }

    /// The fee is zero inside the free allowance.
    function check_feeIsZeroInsideAllowance(
        uint256 bps,
        uint256 freeAllowance,
        uint256 maxPerPayment,
        uint256 amount
    ) public {
        vm.assume(bps <= 30 && amount <= freeAllowance);
        vm.assume(freeAllowance < 2 ** 128 && maxPerPayment < 2 ** 128);
        assert(_quote(bps, freeAllowance, maxPerPayment, amount) == 0);
    }

    /// Two spends accepted less than 24 hours apart never sum above the cap.
    function check_twoSpendsWithinADayStayUnderCap(
        uint256 cap,
        uint256 first,
        uint256 second,
        uint256 gap
    ) public {
        vm.assume(cap < 2 ** 128 && first < 2 ** 128 && second < 2 ** 128);
        vm.assume(gap < 24 hours);
        vm.warp(START);
        SymbolicWindow w = new SymbolicWindow();
        bool okFirst = w.trySpend(first, cap);
        vm.warp(START + gap);
        bool okSecond = w.trySpend(second, cap);
        if (okFirst && okSecond) assert(first + second <= cap);
        if (okFirst) assert(first <= cap);
    }

    /// After 25 hours with no spending the window is empty, whatever was spent before.
    function check_windowEmptiesAfterFullSpan(uint256 cap, uint256 amount, uint256 gap) public {
        vm.assume(cap < 2 ** 128 && amount < 2 ** 128);
        vm.assume(gap >= 25 hours && gap < 3650 days);
        vm.warp(START);
        SymbolicWindow w = new SymbolicWindow();
        w.trySpend(amount, cap);
        vm.warp(START + gap);
        assert(w.peek() == 0);
    }

    /// The live total never exceeds the cap, after any two spends at any times.
    function check_totalNeverAboveCap(uint256 cap, uint256 a, uint256 b, uint256 gap) public {
        vm.assume(cap < 2 ** 128 && a < 2 ** 128 && b < 2 ** 128);
        vm.assume(gap < 3650 days);
        vm.warp(START);
        SymbolicWindow w = new SymbolicWindow();
        w.trySpend(a, cap);
        vm.warp(START + gap);
        w.trySpend(b, cap);
        assert(w.peek() <= cap);
    }
}
