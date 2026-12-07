// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

/// @notice The protocol fee arithmetic, in one place so it can be proven on its own. Used by
///         FeeController to compute a fee and by every wallet to cap whatever fee it is quoted.
library FeeMath {
    /// @notice Hard ceiling: 0.3%. Nothing can raise it.
    uint256 internal constant MAX_FEE_BPS = 30;

    /// @dev The fee on `amount` when `free` of it is still inside the free allowance, at `bps`
    ///      (clamped to the ceiling), capped at `maxPerPayment` unless that is zero. The result
    ///      also goes through `clamp`, so it can never pass 0.3% of the amount whatever the rate
    ///      logic above computed.
    function quote(uint256 amount, uint256 free, uint256 bps, uint256 maxPerPayment)
        internal
        pure
        returns (uint256 fee)
    {
        if (amount <= free) return 0;
        if (bps > MAX_FEE_BPS) bps = MAX_FEE_BPS;
        fee = clamp(amount, (amount - free) * bps / 10_000);
        if (maxPerPayment != 0 && fee > maxPerPayment) fee = maxPerPayment;
    }

    /// @dev `fee` lowered to the ceiling for `amount` if it is above it.
    function clamp(uint256 amount, uint256 fee) internal pure returns (uint256) {
        uint256 maxFee = amount * MAX_FEE_BPS / 10_000;
        return fee > maxFee ? maxFee : fee;
    }
}
