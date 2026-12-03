// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Test, Vm} from "forge-std/Test.sol";
import {IReactive} from "reactive-lib/src/interfaces/IReactive.sol";
import {IPayable} from "reactive-lib/src/interfaces/IPayable.sol";
import {ISystemContract} from "reactive-lib/src/interfaces/ISystemContract.sol";
import {Guardian} from "../src/Guardian.sol";
import {PanicReactive} from "../src/PanicReactive.sol";
import {MockToken} from "../src/MockToken.sol";

/// @dev Stand-in for Reactive Network's system contract (0x8888...8888). Records subscriptions
///      and callback requests so the test harness can play the network's role.
contract MockSystem {
    uint256 constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;

    struct Sub {
        address subscriber;
        uint256 chainId;
        address contract_;
        uint256[4] topics;
    }

    struct Cb {
        address sender;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    Sub[] internal subs;
    Cb[] internal cbs;

    receive() external payable {}

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        subs.push(Sub(msg.sender, c, a, [t0, t1, t2, t3]));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {}

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory c) external {
        cbs.push(Cb(msg.sender, c.chainId, c.recipient, c.gasLimit, c.payload));
    }

    function subCount() external view returns (uint256) {
        return subs.length;
    }

    function cbCount() external view returns (uint256) {
        return cbs.length;
    }

    function cbAt(uint256 i) external view returns (Cb memory) {
        return cbs[i];
    }

    function matches(address subscriber, uint256 chainId, address emitter, bytes32[] memory topics)
        external
        view
        returns (bool)
    {
        for (uint256 i; i < subs.length; i++) {
            Sub storage s = subs[i];
            if (s.subscriber != subscriber) continue;
            if (s.chainId != 0 && s.chainId != chainId) continue;
            if (s.contract_ != address(0) && s.contract_ != emitter) continue;
            bool ok = true;
            for (uint256 t; t < 4; t++) {
                if (s.topics[t] == IGNORE) continue;
                if (t >= topics.length || uint256(topics[t]) != s.topics[t]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }
}

contract PanicButtonTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant PROXY = address(0xC0FFEE);
    uint256 constant BASE = 84532;
    uint256 constant UNI = 1301;

    PanicReactive reactive;
    Guardian gBase;
    Guardian gUni;
    MockToken usdcBase;
    MockToken wethBase;
    MockToken usdcUni;
    MockToken wethUni;

    address user = makeAddr("user");
    address safe = makeAddr("safe");
    address thief = makeAddr("thief");
    address friend = makeAddr("friend");

    mapping(address => uint256) chainOf;
    uint256 cbCursor;
    uint256 reactCalls;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        reactive = new PanicReactive();
        gBase = new Guardian(IPayable(payable(PROXY)), address(reactive));
        gUni = new Guardian(IPayable(payable(PROXY)), address(reactive));
        usdcBase = new MockToken("USD Coin", "USDC");
        wethBase = new MockToken("Wrapped Ether", "WETH");
        usdcUni = new MockToken("USD Coin", "USDC");
        wethUni = new MockToken("Wrapped Ether", "WETH");

        chainOf[address(gBase)] = BASE;
        chainOf[address(usdcBase)] = BASE;
        chainOf[address(wethBase)] = BASE;
        chainOf[address(gUni)] = UNI;
        chainOf[address(usdcUni)] = UNI;
        chainOf[address(wethUni)] = UNI;

        reactive.addChain(BASE, address(gBase));
        reactive.addChain(UNI, address(gUni));

        for (uint256 i; i < 4; i++) {
            MockToken t = [usdcBase, wethBase, usdcUni, wethUni][i];
            t.mint(user, 1000 ether);
        }
        vm.recordLogs();
    }

    // ------------------------------------------------------------------ harness

    /// @dev Plays Reactive Network: delivers matching logs to react(), then executes requested
    ///      callbacks through the "proxy", repeating until the system is quiet.
    function relay() internal {
        for (uint256 round; round < 10; round++) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            bool any;
            for (uint256 i; i < logs.length; i++) {
                uint256 chainId = chainOf[logs[i].emitter];
                if (chainId == 0) continue;
                if (!MockSystem(payable(SYSTEM)).matches(address(reactive), chainId, logs[i].emitter, logs[i].topics)) {
                    continue;
                }
                IReactive.LogRecord memory rec;
                rec.chainId = chainId;
                rec.contractAddress = logs[i].emitter;
                bytes32[] memory t = logs[i].topics;
                rec.topic0 = uint256(t[0]);
                rec.topic1 = t.length > 1 ? uint256(t[1]) : 0;
                rec.topic2 = t.length > 2 ? uint256(t[2]) : 0;
                rec.topic3 = t.length > 3 ? uint256(t[3]) : 0;
                rec.data = logs[i].data;
                rec.txHash = uint256(keccak256(abi.encode(round, i)));
                vm.prank(SYSTEM);
                reactive.react(rec);
                reactCalls++;
                any = true;
            }
            uint256 n = MockSystem(payable(SYSTEM)).cbCount();
            for (; cbCursor < n; cbCursor++) {
                MockSystem.Cb memory cb = MockSystem(payable(SYSTEM)).cbAt(cbCursor);
                assertGe(cb.gasLimit, 100_000, "below network minimum");
                bytes memory p = cb.payload;
                address sender = cb.sender;
                assembly {
                    mstore(add(p, 36), sender) // network overwrites first arg with the reactive contract
                }
                vm.prank(PROXY);
                (bool ok,) = cb.recipient.call{gas: cb.gasLimit}(p);
                assertTrue(ok, "callback reverted");
                any = true;
            }
            if (!any) return;
        }
    }

    function registerEverywhere(uint256 threshold) internal {
        address[] memory tb = new address[](2);
        tb[0] = address(usdcBase);
        tb[1] = address(wethBase);
        address[] memory tu = new address[](2);
        tu[0] = address(usdcUni);
        tu[1] = address(wethUni);

        vm.startPrank(user);
        usdcBase.approve(address(gBase), type(uint256).max);
        wethBase.approve(address(gBase), type(uint256).max);
        usdcUni.approve(address(gUni), type(uint256).max);
        wethUni.approve(address(gUni), type(uint256).max);
        gBase.register(safe, threshold, tb);
        gUni.register(safe, threshold, tu);
        vm.stopPrank();
        relay();
    }

    function allSafe() internal view {
        assertEq(usdcBase.balanceOf(user), 0);
        assertEq(wethBase.balanceOf(user), 0);
        assertEq(usdcUni.balanceOf(user), 0);
        assertEq(wethUni.balanceOf(user), 0);
    }

    // ------------------------------------------------------------------ setup / mirroring

    function test_registrationIsMirroredAndWatched() public {
        registerEverywhere(100 ether);
        assertTrue(reactive.isProtectedActive(BASE, user));
        assertTrue(reactive.isProtectedActive(UNI, user));
        assertEq(reactive.safeOf(BASE, user), safe);
        assertEq(reactive.thresholdOf(UNI, user), 100 ether);
        assertTrue(reactive.watching(BASE, user, address(usdcBase)));
        assertTrue(reactive.watching(UNI, user, address(wethUni)));
        // 9 guardian topics x 2 chains + (transfer, approval) x 4 tokens
        assertEq(MockSystem(payable(SYSTEM)).subCount(), 18 + 8);
    }

    // ------------------------------------------------------------------ tripwires

    function test_manualPanicSweepsBothChains() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        gBase.panic(); // sweeps Base in-tx
        assertEq(usdcBase.balanceOf(safe), 1000 ether);
        assertEq(usdcUni.balanceOf(user), 1000 ether); // Unichain not yet
        relay(); // reactive -> callback -> Unichain swept
        allSafe();
        assertEq(wethUni.balanceOf(safe), 1000 ether);
    }

    function test_largeTransferTripsAndSweepsEverythingElse() public {
        registerEverywhere(100 ether);
        vm.prank(user); // thief holding the key
        usdcBase.transfer(thief, 500 ether);
        relay();
        assertEq(usdcBase.balanceOf(thief), 500 ether, "first move goes through");
        assertEq(usdcBase.balanceOf(safe), 500 ether, "rest of that token rescued");
        allSafe();
    }

    function test_smallTransferDoesNotTrip() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        usdcBase.transfer(friend, 5 ether);
        relay();
        assertEq(usdcUni.balanceOf(user), 1000 ether);
        assertEq(MockSystem(payable(SYSTEM)).cbCount(), 0);
    }

    function test_untrustedApprovalTrips() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        wethUni.approve(thief, type(uint256).max); // drainer signature
        relay();
        allSafe();
    }

    function test_revokingGuardianOnOneChainSweepsTheOther() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        usdcBase.approve(address(gBase), 0); // thief disarms Base guard
        relay();
        assertEq(usdcBase.balanceOf(user), 1000 ether, "revoked token can't be pulled");
        assertEq(wethBase.balanceOf(safe), 1000 ether);
        assertEq(usdcUni.balanceOf(safe), 1000 ether);
        assertEq(wethUni.balanceOf(safe), 1000 ether);
    }

    function test_trustedRecipientDoesNotTripAfterDelay() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        gBase.addTrusted(friend);
        relay();
        vm.prank(user);
        usdcBase.transfer(friend, 200 ether);
        relay();
        assertGt(MockSystem(payable(SYSTEM)).cbCount(), 0, "not trusted yet -> trips");

        // fresh user state: wait out cooldown + delay, refill, send again
        vm.warp(block.timestamp + 1 days + 1);
        usdcBase.mint(user, 1000 ether);
        uint256 before = MockSystem(payable(SYSTEM)).cbCount();
        vm.prank(user);
        usdcBase.transfer(friend, 200 ether);
        relay();
        assertEq(MockSystem(payable(SYSTEM)).cbCount(), before, "trusted -> no trip");
    }

    function test_cooldownLimitsCallbackSpam() public {
        registerEverywhere(0);
        vm.startPrank(user);
        usdcBase.transfer(thief, 1 ether);
        usdcBase.transfer(thief, 1 ether);
        usdcBase.transfer(thief, 1 ether);
        vm.stopPrank();
        relay();
        assertEq(MockSystem(payable(SYSTEM)).cbCount(), 2, "one rescue per chain");
    }

    // ------------------------------------------------------------------ thief can't disarm quickly

    function test_thiefCannotRedirectSafeQuickly() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        gBase.setSafe(thief);
        vm.prank(user);
        gBase.panic();
        assertEq(usdcBase.balanceOf(safe), 1000 ether);
        assertEq(usdcBase.balanceOf(thief), 0);
        // owner cancels by setting the current safe again
        vm.prank(user);
        gBase.setSafe(safe);
        (address p,,,,) = gBase.pendingOf(user);
        assertEq(p, address(0));
    }

    function test_thiefCannotRaiseThresholdOrUnprotectQuickly() public {
        registerEverywhere(100 ether);
        vm.startPrank(user);
        gUni.setThreshold(type(uint256).max);
        gUni.unprotect(address(usdcUni));
        vm.stopPrank();
        relay();
        assertEq(reactive.thresholdOf(UNI, user), 100 ether);
        assertTrue(reactive.isTokenActive(UNI, user, address(usdcUni)));
        vm.prank(user);
        usdcUni.transfer(thief, 200 ether);
        relay();
        allSafe();
    }

    function test_exitTakesEffectAfterDelay() public {
        registerEverywhere(100 ether);
        vm.prank(user);
        gBase.requestExit();
        relay();
        assertTrue(gBase.isActive(user));
        assertTrue(reactive.isProtectedActive(BASE, user));
        vm.warp(block.timestamp + 1 days);
        assertFalse(gBase.isActive(user));
        assertFalse(reactive.isProtectedActive(BASE, user));
    }

    // ------------------------------------------------------------------ auth

    function test_rescueRejectsWrongCaller() public {
        registerEverywhere(100 ether);
        vm.expectRevert();
        gBase.rescue(address(reactive), user);
        vm.prank(PROXY);
        vm.expectRevert();
        gBase.rescue(thief, user);
    }

    function test_reactOnlyFromSystem() public {
        IReactive.LogRecord memory rec;
        vm.expectRevert();
        reactive.react(rec);
    }

    function test_unregisteredUserIgnored() public {
        vm.prank(user);
        usdcBase.transfer(thief, 500 ether);
        relay();
        assertEq(MockSystem(payable(SYSTEM)).cbCount(), 0);
    }
}
