// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

/// @notice Exact rolling sum over the last `count` buckets of `length` seconds each.
/// @dev A window built with `count` buckets bounds spend in any interval of
///      `(count - 1) * length` seconds: 25 hourly buckets bound every 24 hours, 31 daily buckets
///      every 30 days. Buckets live in a ring keyed by `index % count`, and `total` is kept equal to
///      the sum of the live buckets. Rolling forward clears at most `count` buckets.
library RollingWindow {
    uint256 internal constant HOUR = 1 hours;
    uint256 internal constant DAY = 1 days;
    /// @dev 25 hourly buckets: any 24-hour interval.
    uint256 internal constant DAY_BUCKETS = 25;
    /// @dev 31 daily buckets: any 30-day interval.
    uint256 internal constant MONTH_BUCKETS = 31;

    struct Window {
        uint64 lastIndex;
        uint256 total;
        mapping(uint256 slot => uint256 amount) buckets;
    }

    /// @notice Drops buckets that have left the window and returns the live total.
    function roll(Window storage window, uint256 length, uint256 count)
        internal
        returns (uint256 total)
    {
        uint256 index = block.timestamp / length;
        uint256 last = window.lastIndex;
        total = window.total;
        if (index <= last) {
            return total;
        }
        if (total != 0) {
            uint256 steps = index - last;
            if (steps >= count) {
                for (uint256 i = 0; i < count; ++i) {
                    delete window.buckets[i];
                }
                total = 0;
            } else {
                for (uint256 i = 1; i <= steps; ++i) {
                    uint256 slot = (last + i) % count;
                    total -= window.buckets[slot];
                    delete window.buckets[slot];
                }
            }
            window.total = total;
        }
        window.lastIndex = uint64(index);
    }

    /// @notice Adds `amount` to the current bucket. Call `roll` first in the same transaction.
    function add(Window storage window, uint256 amount, uint256 length, uint256 count) internal {
        uint256 slot = (block.timestamp / length) % count;
        window.buckets[slot] += amount;
        window.total += amount;
    }

    /// @notice Removes `amount` from the current bucket, for a refund in the same bucket only.
    /// @dev Returns false without changing state when the amount is no longer in the current
    ///      bucket, so a refund can never reduce spend recorded in an earlier bucket.
    function subtractCurrent(Window storage window, uint256 amount, uint256 length, uint256 count)
        internal
        returns (bool removed)
    {
        uint256 index = block.timestamp / length;
        if (index != window.lastIndex) {
            return false;
        }
        uint256 slot = index % count;
        if (window.buckets[slot] < amount) {
            return false;
        }
        window.buckets[slot] -= amount;
        window.total -= amount;
        return true;
    }

    /// @notice Live total without writing, for views and quotes.
    function peek(Window storage window, uint256 length, uint256 count)
        internal
        view
        returns (uint256 total)
    {
        uint256 index = block.timestamp / length;
        uint256 last = window.lastIndex;
        total = window.total;
        if (index <= last || total == 0) {
            return total;
        }
        uint256 steps = index - last;
        if (steps >= count) {
            return 0;
        }
        for (uint256 i = 1; i <= steps; ++i) {
            total -= window.buckets[(last + i) % count];
        }
    }
}
