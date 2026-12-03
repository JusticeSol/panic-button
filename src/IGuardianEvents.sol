// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice Events emitted by every Guardian. PanicReactive mirrors user config from these,
///         so the reactive contract and the Guardians always agree on who is protected and how.
/// @dev `activeAt == 0` means "effective immediately". A non-zero `activeAt` is a unix timestamp
///      after which the change takes effect (24h delay for anything that weakens protection).
interface IGuardianEvents {
    event Registered(address indexed user, address safe, uint256 threshold);
    event SafeSet(address indexed user, address safe, uint64 activeAt);
    event ThresholdSet(address indexed user, uint256 threshold, uint64 activeAt);
    event TokenProtected(address indexed user, address token);
    event TokenUnprotected(address indexed user, address token, uint64 activeAt);
    event TrustedAdded(address indexed user, address account, uint64 activeAt);
    event TrustedRemoved(address indexed user, address account);
    event ExitRequested(address indexed user, uint64 activeAt);
    event Panic(address indexed user);
    event Rescued(address indexed user, address indexed token, address safe, uint256 amount, bool success);
}
