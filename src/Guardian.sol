// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractCallback} from "reactive-lib/src/base/AbstractCallback.sol";
import {IPayable} from "reactive-lib/src/interfaces/IPayable.sol";
import {IGuardianEvents} from "./IGuardianEvents.sol";
import {Delayed, DelayedLib} from "./Delayed.sol";

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

/// @title Guardian
/// @notice One shared contract per chain. Users approve existing ERC-20s to it, pick a safe address,
///         and from then on a panic (manual, or a tripwire decided by PanicReactive on Reactive Network)
///         sweeps min(balance, allowance) of every protected token to the safe address.
/// @dev Rule of thumb: changes that strengthen protection apply immediately; changes that weaken it
///      (new safe, higher threshold, unprotecting a token, trusting an address, exiting) wait DELAY.
///      Timers use timestamps, never block counts (Base Sepolia produces 200ms blocks).
contract Guardian is AbstractCallback, IGuardianEvents {
    using DelayedLib for Delayed;

    uint64 public constant DELAY = 24 hours;
    uint256 public constant MAX_TOKENS = 10;

    struct Account {
        bool registered;
        uint64 exitAt;
        Delayed safe;
        Delayed threshold;
        address[] tokens;
    }

    mapping(address => Account) internal _accounts;
    mapping(address => mapping(address => bool)) public isListed;
    mapping(address => mapping(address => uint64)) public unprotectAt;
    mapping(address => mapping(address => uint64)) public trustedAt;

    error NotRegistered();
    error AlreadyRegistered();
    error InvalidSafe();
    error InvalidAccount();
    error TooManyTokens();
    error NotProtected();

    modifier onlyActive() {
        if (!isActive(msg.sender)) revert NotRegistered();
        _;
    }

    /// @param callbackProxy_ Reactive callback proxy on this chain.
    /// @param reactive_ The PanicReactive contract on Reactive Network allowed to trigger rescues.
    constructor(IPayable callbackProxy_, address reactive_) payable AbstractCallback(callbackProxy_, reactive_) {}

    // ------------------------------------------------------------------ setup

    function register(address safe, uint256 threshold, address[] calldata tokens) external {
        if (isActive(msg.sender)) revert AlreadyRegistered();
        _checkSafe(safe);
        Account storage a = _accounts[msg.sender];

        // Re-registering after an exit starts from a clean token list.
        for (uint256 i; i < a.tokens.length; i++) {
            isListed[msg.sender][a.tokens[i]] = false;
            unprotectAt[msg.sender][a.tokens[i]] = 0;
        }
        delete a.tokens;

        a.registered = true;
        a.exitAt = 0;
        a.safe.set(uint160(safe), 0);
        a.threshold.set(threshold, 0);
        emit Registered(msg.sender, safe, threshold);

        for (uint256 i; i < tokens.length; i++) {
            _protect(msg.sender, tokens[i]);
        }
    }

    function protect(address token) external onlyActive {
        _protect(msg.sender, token);
    }

    function unprotect(address token) external onlyActive {
        if (!isTokenActive(msg.sender, token)) revert NotProtected();
        uint64 at = _later();
        unprotectAt[msg.sender][token] = at;
        emit TokenUnprotected(msg.sender, token, at);
    }

    /// @notice Setting the safe back to its current value cancels a pending change immediately.
    function setSafe(address newSafe) external onlyActive {
        _checkSafe(newSafe);
        Delayed storage s = _accounts[msg.sender].safe;
        uint64 at = (uint160(newSafe) == s.value()) ? 0 : _later();
        s.set(uint160(newSafe), at);
        emit SafeSet(msg.sender, newSafe, at);
    }

    /// @notice Lowering the threshold (more sensitive) is immediate; raising it waits DELAY.
    function setThreshold(uint256 threshold) external onlyActive {
        Delayed storage t = _accounts[msg.sender].threshold;
        uint64 at = threshold <= t.value() ? 0 : _later();
        t.set(threshold, at);
        emit ThresholdSet(msg.sender, threshold, at);
    }

    /// @notice Trusted addresses can receive transfers / approvals without tripping the wire.
    ///         Trust becomes active after DELAY so a thief can't whitelist themselves.
    function addTrusted(address account) external onlyActive {
        if (account == address(0)) revert InvalidAccount();
        uint64 current = trustedAt[msg.sender][account];
        if (current != 0 && current <= block.timestamp) return; // already trusted
        uint64 at = _later();
        trustedAt[msg.sender][account] = at;
        emit TrustedAdded(msg.sender, account, at);
    }

    function removeTrusted(address account) external {
        trustedAt[msg.sender][account] = 0;
        emit TrustedRemoved(msg.sender, account);
    }

    function requestExit() external onlyActive {
        uint64 at = _later();
        _accounts[msg.sender].exitAt = at;
        emit ExitRequested(msg.sender, at);
    }

    function cancelExit() external onlyActive {
        _accounts[msg.sender].exitAt = 0;
        emit ExitRequested(msg.sender, 0);
    }

    // ------------------------------------------------------------------ panic

    /// @notice Sweeps this chain right now. PanicReactive sees the Panic event and sweeps every other chain.
    function panic() external onlyActive {
        _rescue(msg.sender);
        emit Panic(msg.sender);
    }

    /// @notice Callback from Reactive Network. The first argument is overwritten by the network
    ///         with the address of the reactive contract that requested it.
    function rescue(address reactive_, address user)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        if (!isActive(user)) return;
        _rescue(user);
    }

    /// @notice Settle any callback debt with the ETH this contract holds.
    function coverDebt() external {
        _coverDebt();
    }

    // ------------------------------------------------------------------ views

    function isActive(address user) public view returns (bool) {
        Account storage a = _accounts[user];
        return a.registered && (a.exitAt == 0 || block.timestamp < a.exitAt);
    }

    function isTokenActive(address user, address token) public view returns (bool) {
        uint64 u = unprotectAt[user][token];
        return isListed[user][token] && (u == 0 || block.timestamp < u);
    }

    function isTrusted(address user, address account) public view returns (bool) {
        uint64 t = trustedAt[user][account];
        return t != 0 && block.timestamp >= t;
    }

    function safeOf(address user) public view returns (address) {
        return address(uint160(_accounts[user].safe.value()));
    }

    function thresholdOf(address user) public view returns (uint256) {
        return _accounts[user].threshold.value();
    }

    function tokensOf(address user) external view returns (address[] memory) {
        return _accounts[user].tokens;
    }

    function pendingOf(address user)
        external
        view
        returns (address pendingSafe, uint64 safeAt, uint256 pendingThreshold, uint64 thresholdAt, uint64 exitAt)
    {
        Account storage a = _accounts[user];
        if (a.safe.at > block.timestamp) (pendingSafe, safeAt) = (address(uint160(a.safe.pending)), a.safe.at);
        if (a.threshold.at > block.timestamp) (pendingThreshold, thresholdAt) = (a.threshold.pending, a.threshold.at);
        exitAt = a.exitAt;
    }

    // ------------------------------------------------------------------ internals

    function _rescue(address user) internal {
        address safe = safeOf(user);
        address[] storage tokens = _accounts[user].tokens;
        for (uint256 i; i < tokens.length; i++) {
            address token = tokens[i];
            if (!isTokenActive(user, token)) continue;
            uint256 amount = _rescuable(token, user);
            if (amount == 0) continue;
            (bool ok, bytes memory ret) =
                token.call(abi.encodeWithSelector(0x23b872dd, user, safe, amount)); // transferFrom
            bool success = ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
            emit Rescued(user, token, safe, amount, success);
        }
    }

    function _rescuable(address token, address user) internal view returns (uint256) {
        try IERC20Like(token).balanceOf(user) returns (uint256 bal) {
            try IERC20Like(token).allowance(user, address(this)) returns (uint256 allow) {
                return bal < allow ? bal : allow;
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    function _protect(address user, address token) internal {
        if (token == address(0) || token.code.length == 0) revert InvalidAccount();
        if (!isListed[user][token]) {
            Account storage a = _accounts[user];
            if (a.tokens.length >= MAX_TOKENS) _prune(user);
            if (a.tokens.length >= MAX_TOKENS) revert TooManyTokens();
            a.tokens.push(token);
            isListed[user][token] = true;
        }
        unprotectAt[user][token] = 0;
        emit TokenProtected(user, token);
    }

    /// @dev Drops tokens whose unprotect delay has passed, to make room for new ones.
    function _prune(address user) internal {
        address[] storage tokens = _accounts[user].tokens;
        uint256 i;
        while (i < tokens.length) {
            address t = tokens[i];
            uint64 u = unprotectAt[user][t];
            if (u != 0 && block.timestamp >= u) {
                isListed[user][t] = false;
                unprotectAt[user][t] = 0;
                tokens[i] = tokens[tokens.length - 1];
                tokens.pop();
            } else {
                i++;
            }
        }
    }

    function _checkSafe(address safe) internal view {
        if (safe == address(0) || safe == msg.sender || safe == address(this)) revert InvalidSafe();
    }

    function _later() internal view returns (uint64) {
        return uint64(block.timestamp + DELAY);
    }
}
