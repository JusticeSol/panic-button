// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {AbstractReactive} from "reactive-lib/src/base/AbstractReactive.sol";
import {ISystemContract} from "reactive-lib/src/interfaces/ISystemContract.sol";
import {IGuardianEvents} from "./IGuardianEvents.sol";
import {Delayed, DelayedLib} from "./Delayed.sol";

/// @title PanicReactive
/// @notice Lives on Reactive Network. Mirrors every user's Guardian config from Guardian events,
///         watches their protected tokens, and decides on its own when a wallet looks compromised.
///         When it trips, it requests a `rescue(user)` callback on every chain the user is registered on.
contract PanicReactive is AbstractReactive, IGuardianEvents {
    using DelayedLib for Delayed;

    enum Reason {
        ManualPanic, //       user pressed panic() on some chain -> sweep all the other chains
        LargeTransfer, //     protected token sent to an untrusted address, amount >= threshold
        UntrustedApproval, // protected token approved to an untrusted spender (how drainers start)
        GuardianRevoked //    approval to the Guardian dropped to 0 (thief disarming the guard)
    }

    uint64 public constant CALLBACK_GAS_LIMIT = 1_000_000;
    /// @notice Automatic trips for the same user are rate-limited so a drainer's burst of
    ///         transfers doesn't fan out into dozens of identical callbacks. Timestamp-based.
    uint256 public constant COOLDOWN = 30 seconds;

    uint256 private constant TRANSFER_TOPIC = uint256(keccak256("Transfer(address,address,uint256)"));
    uint256 private constant APPROVAL_TOPIC = uint256(keccak256("Approval(address,address,uint256)"));

    struct UserCfg {
        bool registered;
        uint64 exitAt;
        Delayed safe;
        Delayed threshold;
    }

    address public immutable owner;
    uint256[] public chainIds;
    mapping(uint256 chainId => address guardian) public guardianOf;

    mapping(uint256 => mapping(address => UserCfg)) internal _cfg;
    mapping(uint256 => mapping(address => mapping(address => bool))) public isListed;
    mapping(uint256 => mapping(address => mapping(address => uint64))) public unprotectAt;
    mapping(uint256 => mapping(address => mapping(address => uint64))) public trustedAt;
    mapping(uint256 => mapping(address => mapping(address => bool))) public watching;
    mapping(address => uint256) public lastTrip;

    event ChainAdded(uint256 indexed chainId, address guardian);
    event Watching(uint256 indexed chainId, address indexed user, address token);
    event Tripped(address indexed user, uint256 indexed originChainId, Reason reason, uint256 originTxHash);
    event RescueRequested(address indexed user, uint256 indexed chainId, address guardian);

    error NotOwner();
    error ChainExists();

    constructor() payable {
        owner = msg.sender;
    }

    /// @notice Registers a Guardian deployment and subscribes to its config + panic events.
    function addChain(uint256 chainId, address guardian) external {
        if (msg.sender != owner) revert NotOwner();
        if (guardianOf[chainId] != address(0)) revert ChainExists();
        guardianOf[chainId] = guardian;
        chainIds.push(chainId);

        uint256[9] memory topics = [
            uint256(IGuardianEvents.Registered.selector),
            uint256(IGuardianEvents.SafeSet.selector),
            uint256(IGuardianEvents.ThresholdSet.selector),
            uint256(IGuardianEvents.TokenProtected.selector),
            uint256(IGuardianEvents.TokenUnprotected.selector),
            uint256(IGuardianEvents.TrustedAdded.selector),
            uint256(IGuardianEvents.TrustedRemoved.selector),
            uint256(IGuardianEvents.ExitRequested.selector),
            uint256(IGuardianEvents.Panic.selector)
        ];
        for (uint256 i; i < topics.length; i++) {
            SYSTEM.subscribe(chainId, guardian, topics[i], REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        emit ChainAdded(chainId, guardian);
    }

    function coverDebt() external {
        _coverDebt();
    }

    function withdraw(uint256 amount) external {
        if (msg.sender != owner) revert NotOwner();
        _pay(payable(owner), amount);
    }

    // ------------------------------------------------------------------ react

    function react(LogRecord calldata log) external onlySystem {
        if (log.contractAddress == guardianOf[log.chainId]) {
            _onGuardianEvent(log);
        } else if (log.topic0 == TRANSFER_TOPIC || log.topic0 == APPROVAL_TOPIC) {
            _onTokenEvent(log);
        }
    }

    function _onGuardianEvent(LogRecord calldata log) internal {
        uint256 chainId = log.chainId;
        address user = address(uint160(log.topic1));
        bytes32 sel = bytes32(log.topic0);
        UserCfg storage c = _cfg[chainId][user];

        if (sel == IGuardianEvents.Registered.selector) {
            (address safe, uint256 threshold) = abi.decode(log.data, (address, uint256));
            c.registered = true;
            c.exitAt = 0;
            c.safe.set(uint160(safe), 0);
            c.threshold.set(threshold, 0);
        } else if (sel == IGuardianEvents.SafeSet.selector) {
            (address safe, uint64 at) = abi.decode(log.data, (address, uint64));
            c.safe.set(uint160(safe), at);
        } else if (sel == IGuardianEvents.ThresholdSet.selector) {
            (uint256 threshold, uint64 at) = abi.decode(log.data, (uint256, uint64));
            c.threshold.set(threshold, at);
        } else if (sel == IGuardianEvents.TokenProtected.selector) {
            address token = abi.decode(log.data, (address));
            isListed[chainId][user][token] = true;
            unprotectAt[chainId][user][token] = 0;
            _watch(chainId, user, token);
        } else if (sel == IGuardianEvents.TokenUnprotected.selector) {
            (address token, uint64 at) = abi.decode(log.data, (address, uint64));
            unprotectAt[chainId][user][token] = at;
        } else if (sel == IGuardianEvents.TrustedAdded.selector) {
            (address account, uint64 at) = abi.decode(log.data, (address, uint64));
            trustedAt[chainId][user][account] = at;
        } else if (sel == IGuardianEvents.TrustedRemoved.selector) {
            address account = abi.decode(log.data, (address));
            trustedAt[chainId][user][account] = 0;
        } else if (sel == IGuardianEvents.ExitRequested.selector) {
            c.exitAt = abi.decode(log.data, (uint64));
        } else if (sel == IGuardianEvents.Panic.selector) {
            // panic() already swept the origin chain in the same transaction.
            _trip(user, chainId, Reason.ManualPanic, log.txHash, true);
        }
    }

    function _onTokenEvent(LogRecord calldata log) internal {
        if (log.data.length != 32) return; // ERC-721 Transfer/Approval share topic0 but carry no data
        uint256 chainId = log.chainId;
        address token = log.contractAddress;
        address user = address(uint160(log.topic1));
        address counterparty = address(uint160(log.topic2));
        uint256 amount = abi.decode(log.data, (uint256));

        if (!isProtectedActive(chainId, user) || !isTokenActive(chainId, user, token)) return;
        address guardian = guardianOf[chainId];

        if (log.topic0 == APPROVAL_TOPIC) {
            if (counterparty == guardian) {
                if (amount == 0) _trip(user, chainId, Reason.GuardianRevoked, log.txHash, false);
            } else if (amount > 0 && !isTrusted(chainId, user, counterparty)) {
                _trip(user, chainId, Reason.UntrustedApproval, log.txHash, false);
            }
        } else {
            if (counterparty == safeOf(chainId, user) || isTrusted(chainId, user, counterparty)) return;
            if (amount >= thresholdOf(chainId, user)) {
                _trip(user, chainId, Reason.LargeTransfer, log.txHash, false);
            }
        }
    }

    function _trip(address user, uint256 originChainId, Reason reason, uint256 txHash, bool skipOrigin) internal {
        if (reason != Reason.ManualPanic) {
            if (lastTrip[user] != 0 && block.timestamp < lastTrip[user] + COOLDOWN) return;
            lastTrip[user] = block.timestamp;
        }
        emit Tripped(user, originChainId, reason, txHash);

        for (uint256 i; i < chainIds.length; i++) {
            uint256 chainId = chainIds[i];
            if (skipOrigin && chainId == originChainId) continue;
            if (!isProtectedActive(chainId, user)) continue;
            address guardian = guardianOf[chainId];
            SYSTEM.requestCallbackV_1_0(
                ISystemContract.CallbackConfiguration_V_1_0({
                    chainId: chainId,
                    recipient: guardian,
                    gasLimit: CALLBACK_GAS_LIMIT,
                    payload: abi.encodeWithSignature("rescue(address,address)", address(0), user)
                })
            );
            emit RescueRequested(user, chainId, guardian);
        }
    }

    /// @dev Runtime subscription, one per (user, token): only the transfers and approvals that
    ///      matter reach react(), so the contract never pays for unrelated traffic.
    function _watch(uint256 chainId, address user, address token) internal {
        if (watching[chainId][user][token]) return;
        watching[chainId][user][token] = true;
        uint256 u = uint256(uint160(user));
        SYSTEM.subscribe(chainId, token, TRANSFER_TOPIC, u, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(chainId, token, APPROVAL_TOPIC, u, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit Watching(chainId, user, token);
    }

    // ------------------------------------------------------------------ views

    function isProtectedActive(uint256 chainId, address user) public view returns (bool) {
        UserCfg storage c = _cfg[chainId][user];
        return c.registered && (c.exitAt == 0 || block.timestamp < c.exitAt);
    }

    function isTokenActive(uint256 chainId, address user, address token) public view returns (bool) {
        uint64 u = unprotectAt[chainId][user][token];
        return isListed[chainId][user][token] && (u == 0 || block.timestamp < u);
    }

    function isTrusted(uint256 chainId, address user, address account) public view returns (bool) {
        uint64 t = trustedAt[chainId][user][account];
        return t != 0 && block.timestamp >= t;
    }

    function safeOf(uint256 chainId, address user) public view returns (address) {
        return address(uint160(_cfg[chainId][user].safe.value()));
    }

    function thresholdOf(uint256 chainId, address user) public view returns (uint256) {
        return _cfg[chainId][user].threshold.value();
    }

    function chainCount() external view returns (uint256) {
        return chainIds.length;
    }
}
