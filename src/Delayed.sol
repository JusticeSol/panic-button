// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice A value whose changes can be scheduled for later. Used for every setting that
///         would weaken protection if a thief changed it.
struct Delayed {
    uint256 current;
    uint256 pending;
    uint64 at; // 0 = nothing pending
}

library DelayedLib {
    /// @return the value in force right now (timestamp-based, never block counts).
    function value(Delayed storage d) internal view returns (uint256) {
        return (d.at != 0 && block.timestamp >= d.at) ? d.pending : d.current;
    }

    /// @param at 0 applies `v` immediately and cancels anything pending;
    ///           otherwise `v` takes effect at timestamp `at`.
    function set(Delayed storage d, uint256 v, uint64 at) internal {
        uint256 cur = value(d);
        if (at == 0) {
            d.current = v;
            d.pending = 0;
            d.at = 0;
        } else {
            d.current = cur;
            d.pending = v;
            d.at = at;
        }
    }
}
