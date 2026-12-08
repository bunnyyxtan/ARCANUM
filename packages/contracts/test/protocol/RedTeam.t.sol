// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Vm } from "forge-std/Vm.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { AgentLimits, TokenConfig } from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";
import { MisbehavingFeeToken } from "./GuardianRace.t.sol";

/// @notice Red-team tests, written as the attacker. Every assertion states what must hold if the
///         defence works, so a FAILING test means the attack WORKS. Each test name starts with the
///         item number of the review it answers. Nothing here changes `src`.
contract RedTeamTest is ArcanumBase {
    address internal thief = address(0xBAD1);
    address internal newOwner = address(0xC0FFEE);
    uint256 internal constant RECOVERY = 3 days;
    uint256 internal constant DELAY = 4 days; // recovery delay + 1 day, the shortest allowed

    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    // ------------------------------------------------------------------ helpers

    function _arm() internal {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, RECOVERY);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();
    }

    function _recover() internal {
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);
    }

    function _cancelAll() internal {
        vm.prank(guardianA);
        guardianModule.cancelQueued(address(wallet));
        vm.prank(guardianB);
        guardianModule.cancelQueued(address(wallet));
    }

    function _drain() internal view returns (bytes memory) {
        return abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
    }

    function _tryExecute(uint256 nonce, bytes memory data) internal returns (bool ok) {
        (ok,) = address(wallet).call(abi.encodeCall(ArcanumWallet.execute, (nonce, data)));
    }

    /// The thief holds the owner key; one guardian (C) is hostile and cancels with it.
    function _hostileCancel() internal {
        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet));
    }

    function _scoreFor(ArcanumWallet w, uint256 sigma, uint256 deadline, uint256 key)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(oracle),
                address(w),
                sigma,
                oracle.scoreNonce(address(w)),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }

    // =================================================================== 1. owner key + one guardian

    /// ATTACK: the thief queues a drain, guardians start a recovery, and the thief plus ONE hostile
    /// guardian cancel it just before the drain matures. The honest guardians re-vote at once, but
    /// the new recovery lands three days later, after the drain. Defence expected: the funds stay.
    function test_1a_lateCancelOfTheRecovery_thenTheRevoteLandsAfterTheDrain() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(owner);
        wallet.schedule(_drain()); // matures t0 + 4 days

        vm.warp(t0 + 12 hours);
        _recover(); // lands t0 + 3.5 days: before the drain, so far

        vm.warp(t0 + DELAY - 1 hours);
        _hostileCancel(); // FIX: cancelling a recovery also wipes the queue, so the drain dies too
        _recover(); // new round, lands t0 + 7 days - 1 hour

        vm.warp(t0 + DELAY);
        _tryExecute(1, _drain());
        assertEq(usdc.balanceOf(thief), 0, "the drain ran before the re-voted recovery");
    }

    /// DEFENCE: the honest threshold answers the hostile cancel with a cancel-all, which wipes the
    /// queue before the drain matures; the thief's new drain matures after the recovery lands.
    function test_1b_honestGuardiansAnswerWithCancelAll() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(owner);
        wallet.schedule(_drain());
        vm.warp(t0 + 12 hours);
        _recover();

        vm.warp(t0 + DELAY - 1 hours);
        _hostileCancel();
        _recover();
        _cancelAll(); // the drain is dead
        vm.prank(owner);
        wallet.schedule(_drain()); // nonce 2: matures a full delay after now

        vm.warp(t0 + DELAY + 1);
        assertFalse(_tryExecute(1, _drain()), "the first drain must be dead");
        vm.warp(t0 + DELAY - 1 hours + RECOVERY);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner, "the recovery landed");
        vm.warp(t0 + 2 * DELAY);
        assertFalse(_tryExecute(2, _drain()), "the re-queued drain is dead after recovery");
        assertEq(usdc.balanceOf(thief), 0);
        assertEq(usdc.balanceOf(address(wallet)), 10_000 * USDC);
    }

    /// KNOWN TRADE-OFF (accepted): thief plus one hostile guardian can cancel every recovery, again
    /// and again, so a recovery never lands while they collude. What they cannot do is move funds:
    /// every cancel also wipes the queue, so no queued action ever executes across the rounds, and
    /// the thief only gets the instant allowance. Guardians should veto or cancel-all first.
    function test_1c_theHostileGuardianCancelsEveryRecovery_butNoQueuedActionEverRuns() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 4; ++i) {
            vm.warp(t0 + i * 2 days);
            vm.prank(owner);
            wallet.schedule(_drain()); // nonce i + 1, matures 4 days later
            _recover();
            vm.warp(t0 + i * 2 days + 1 days);
            _hostileCancel(); // wipes the queue together with the recovery
            assertFalse(_tryExecute(i + 1, _drain()), "a queued drain survived the cancel");
        }
        vm.warp(t0 + 20 days);
        for (uint256 n = 1; n <= 4; ++n) {
            assertFalse(_tryExecute(n, _drain()), "no queued action may ever run");
        }
        assertEq(usdc.balanceOf(thief), 0);
        assertEq(wallet.owner(), owner, "accepted: the recovery never landed while they collude");
    }

    // =================================================================== 2. delay limits

    function test_2a_theMaximaFit() public view {
        // 30 days is the longest owner delay; the longest recovery delay plus the margin is 30.
        assertEq(guardianModule.MAX_RECOVERY_DELAY(), 29 days);
        assertLe(
            guardianModule.MAX_RECOVERY_DELAY() + guardianModule.COUPLING_MARGIN(),
            30 days,
            "a guardian setup could be left with an owner delay that can never be armed"
        );
    }

    function test_2b_29DayRecoveryWith30DayOwnerDelayIsValid_andOneSecondMoreIsRefused() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        _configureGuardians(_guardians(), 2, 29 days);
        wallet.setOwnerDelay(30 days); // exactly the margin: allowed
        vm.stopPrank();
        assertEq(wallet.ownerDelay(), 30 days);

        // One second over the line cannot even be configured.
        ArcanumWallet w2 = ArcanumWallet(factory.createWallet(owner, bytes32("w2")));
        vm.prank(owner);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        w2.ownerCall(
            address(guardianModule),
            abi.encodeCall(GuardianModule.configure, (_guardians(), 2, 29 days + 1))
        );
    }

    /// The owner is never stuck: with the delay off, the guardian config is replaced at once.
    function test_2c_theOwnerCanAlwaysShortenTheRecoveryDelayWhileTheDelayIsOff() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        _configureGuardians(_guardians(), 2, 29 days);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(29 days); // below the margin for this recovery delay
        _configureGuardians(_guardians(), 2, 7 days); // immediate: the delay is off
        wallet.setOwnerDelay(8 days);
        vm.stopPrank();
        assertEq(wallet.ownerDelay(), 8 days);
    }

    /// The console's defaults (apps/web): recovery delay 7 days, needed owner delay = recovery +
    /// 24 hours. That is exactly the contract's minimum. The old fork test's 1 day + 2 days is not.
    function test_2d_theConsoleDefaultsValidate_andTheOldForkValuesDoNot() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        _configureGuardians(_guardians(), 2, 7 days);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(8 days - 1 hours); // under the console's own bar
        wallet.setOwnerDelay(8 days);
        vm.stopPrank();

        ArcanumWallet w2 = ArcanumWallet(factory.createWallet(owner, bytes32("old")));
        vm.startPrank(owner);
        w2.setInstantAllowance(address(usdc), 1 * USDC);
        w2.ownerCall(
            address(guardianModule),
            abi.encodeCall(GuardianModule.configure, (_guardians(), 2, 2 days))
        );
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        w2.setOwnerDelay(1 days); // the old fork test's values
        vm.stopPrank();
    }

    // =================================================================== 3. stale votes

    /// KNOWN TRADE-OFF (accepted): guardian A votes a cancel-all while nothing is queued. Weeks later
    /// the owner queues a legitimate action and guardian B votes once: A's old vote still counts and
    /// the queue is wiped. Votes never expire; it takes the threshold of guardians either way.
    function test_3a_aStaleCancelAllVoteStillCountsAndWipesALaterQueue() public {
        _arm();
        vm.prank(guardianA);
        guardianModule.cancelQueued(address(wallet)); // nothing queued
        vm.warp(block.timestamp + 20 days);
        bytes memory legit = abi.encodeCall(ArcanumWallet.setOwnerDelay, (6 days));
        vm.prank(owner);
        wallet.schedule(legit);
        vm.prank(guardianB);
        guardianModule.cancelQueued(address(wallet));
        // The stored eta entry survives the epoch change but can no longer run.
        vm.warp(block.timestamp + DELAY);
        assertFalse(
            _tryExecute(1, legit), "accepted: the old vote plus one new vote wiped the queue"
        );
    }

    /// KNOWN TRADE-OFF (accepted): same shape for a recovery vote: it persists until the round ends.
    function test_3b_aStaleRecoveryVoteStillCounts() public {
        _arm();
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.warp(block.timestamp + 30 days);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);
        (, uint64 eta,,,,) = guardianModule.recoveries(address(wallet));
        assertEq(
            eta, block.timestamp + RECOVERY, "accepted: a 30 day old vote still counted toward it"
        );
    }

    // =================================================================== 4. fee volume

    function _fee30() internal {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    /// ATTACK: pick a gas limit where the payment succeeds but `record` is starved. Defence
    /// expected: no successful payment skips the volume record.
    function test_4a_noGasLimitLetsAPaymentSkipTheVolumeRecord() public {
        _fee30();
        vm.prank(agent);
        wallet.pay(address(usdc), vendor, 1 * USDC, bytes32("warm"));

        uint256 successes;
        for (uint256 g = 150_000; g <= 700_000; g += 997) {
            uint256 state = vm.snapshotState();
            uint256 volBefore = fees.volumeOf(address(wallet), address(usdc));
            vm.prank(agent);
            (bool ok,) = address(wallet).call{ gas: g }(
                abi.encodeCall(ArcanumWallet.pay, (address(usdc), vendor, 1 * USDC, bytes32("m")))
            );
            uint256 volAfter = fees.volumeOf(address(wallet), address(usdc));
            vm.revertToState(state);
            if (ok) {
                ++successes;
                assertEq(
                    volAfter - volBefore, 1 * USDC, "ATTACK WORKS: paid without recording volume"
                );
            }
        }
        assertGt(successes, 0, "the sweep never reached a successful payment");
    }

    /// A monitor wants to see "quoted fee vs fee paid". The fee leg is skipped here (the token
    /// reverts on the fee transfer). Defence expected: some event carries the quoted fee.
    function test_4b_isThereAnEventThatShowsTheQuotedFee() public {
        MisbehavingFeeToken odd = new MisbehavingFeeToken();
        odd.set(MisbehavingFeeToken.Mode.REVERT, treasury);
        odd.mint(address(wallet), 10_000 * USDC);
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(odd), 0, 0, tiers);
        vm.startPrank(owner);
        wallet.setToken(address(odd), TokenConfig(true, 200 * USDC, 500 * USDC, 1_000 * USDC, 0));
        wallet.setAgentLimits(
            agent, address(odd), AgentLimits(200 * USDC, 500 * USDC, 1_000 * USDC)
        );
        vm.stopPrank();

        (uint256 quoted,) = fees.quote(address(wallet), address(odd), 100 * USDC);
        assertGt(quoted, 0, "setup: a fee is quoted");

        vm.recordLogs();
        vm.prank(agent);
        wallet.pay(address(odd), vendor, 100 * USDC, bytes32("m"));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 executed =
            keccak256("PaymentExecuted(address,address,address,uint256,uint256,bytes32,bytes32)");
        bool quoteVisible;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(wallet) && logs[i].topics[0] == executed) {
                (uint256 amount, uint256 feePaid,,) =
                    abi.decode(logs[i].data, (uint256, uint256, bytes32, bytes32));
                assertEq(amount, 100 * USDC);
                assertEq(feePaid, 0, "the event shows the fee PAID: zero");
            } else if (logs[i].emitter == address(fees) || logs[i].emitter == address(wallet)) {
                quoteVisible = true; // any other fee-related event
            }
        }
        // KNOWN GAP (accepted): no event shows the quoted fee next to the paid fee. A monitor
        // compares PaymentExecuted.fee with FeeController.quote(wallet, token, amount) off-chain.
        assertFalse(quoteVisible, "accepted: only the fee PAID is emitted");
    }

    // =================================================================== 5. oracle

    /// KNOWN TRADE-OFF (accepted): the signer signs a high score for nonce n with a far deadline,
    /// then a lower one for the same nonce to replace it. An outsider chooses which to submit and
    /// the first one wins. The scoring service must sign one score per nonce with a 1 to 2 minute
    /// deadline.
    function test_5a_anOutsiderPicksWhichSameNonceScoreToSubmit() public {
        uint256 far = block.timestamp + 30 days;
        bytes memory high = _scoreFor(wallet, 900, far, oracleKey); // signed first
        bytes memory low = _scoreFor(wallet, 100, far, oracleKey); // signed later, meant to replace it
        vm.prank(stranger);
        oracle.submitScore(address(wallet), 900, far, high); // the outsider submits the old one
        vm.expectRevert(); // the replacement is now dead (nonce used)
        oracle.submitScore(address(wallet), 100, far, low);
        vm.prank(stranger);
        oracle.triggerFreeze(address(wallet), "x");
        assertTrue(wallet.frozen(), "accepted: the superseded score froze the wallet");
    }

    /// KNOWN TRADE-OFF (accepted): a score signed long ago is "fresh" the moment an outsider submits
    /// it: maxScoreAge counts from submission, not from signing. Scores are only as short-lived as
    /// the deadline the signer picks.
    function test_5b_anOldSignedScoreIsFreshWhenSubmittedLate() public {
        uint256 far = block.timestamp + 30 days;
        bytes memory sig = _scoreFor(wallet, 900, far, oracleKey);
        vm.warp(block.timestamp + 20 days);
        vm.prank(stranger);
        oracle.submitScore(address(wallet), 900, far, sig);
        vm.prank(stranger);
        oracle.triggerFreeze(address(wallet), "late");
        assertTrue(wallet.frozen(), "accepted: a 20 day old signed score froze the wallet");
    }

    /// A hostile signer freezes N opted-in wallets; every owner clears at once; the cooldown stops an
    /// immediate refreeze but allows one every hour; the Safe replacing the signer ends it.
    function test_5c_massFreeze_ownersClear_cooldownAllowsOneAnHour_signerRotationEndsIt() public {
        uint256 n = 5;
        ArcanumWallet[] memory ws = new ArcanumWallet[](n);
        for (uint256 i = 0; i < n; ++i) {
            ws[i] = ArcanumWallet(factory.createWallet(owner, bytes32(uint256(100 + i))));
            _freezeWith(ws[i], oracleKey);
            assertTrue(ws[i].frozen());
            vm.prank(owner);
            ws[i].unfreeze(); // oracle-only: immediate
            assertFalse(ws[i].frozen());
        }
        // The hostile signer tries again at once: refused for every wallet.
        for (uint256 i = 0; i < n; ++i) {
            uint256 far = block.timestamp + 1 days;
            oracle.submitScore(address(ws[i]), 900, far, _scoreFor(ws[i], 900, far, oracleKey));
            vm.expectRevert(AnomalyOracle.FreezeCooldown.selector);
            oracle.triggerFreeze(address(ws[i]), "again");
        }
        // After an hour it works again, once per hour per wallet.
        vm.warp(block.timestamp + 1 hours);
        for (uint256 i = 0; i < n; ++i) {
            oracle.triggerFreeze(address(ws[i]), "hourly");
            assertTrue(ws[i].frozen(), "the cooldown lets one freeze through every hour");
            vm.prank(owner);
            ws[i].unfreeze();
        }
        // The oracle's owner (the Safe in production) replaces the signer: old keys are dead.
        vm.prank(timelock);
        oracle.setSigner(address(0x5160));
        vm.warp(block.timestamp + 1 hours);
        uint256 deadline = block.timestamp + 1 days;
        bytes memory oldKeySig = _scoreFor(ws[0], 900, deadline, oracleKey);
        vm.expectRevert(); // SignatureInvalid
        oracle.submitScore(address(ws[0]), 900, deadline, oldKeySig);
    }

    function _freezeWith(ArcanumWallet w, uint256 key) internal {
        uint256 deadline = block.timestamp + 1 days;
        oracle.submitScore(address(w), 900, deadline, _scoreFor(w, 900, deadline, key));
        oracle.triggerFreeze(address(w), "mass");
    }

    /// KNOWN TRADE-OFF (accepted): the freeze reason is whatever the caller passes (an outsider), and
    /// it ends up in the wallet's WalletFrozen event as `data`. Anything that renders it must treat
    /// it as untrusted text.
    function test_5d_theFreezeReasonBytesAreChosenByTheCaller() public {
        uint256 deadline = block.timestamp + 1 days;
        oracle.submitScore(
            address(wallet), 900, deadline, _scoreFor(wallet, 900, deadline, oracleKey)
        );
        bytes memory evil = bytes("<img src=x onerror=alert(1)> https://evil.example");
        vm.recordLogs();
        vm.prank(stranger);
        oracle.triggerFreeze(address(wallet), evil);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 frozenTopic = keccak256("WalletFrozen(uint8,uint8,address,bytes)");
        bool carried;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(wallet) && logs[i].topics[0] == frozenTopic) {
                (,,, bytes memory data) = abi.decode(logs[i].data, (uint8, uint8, address, bytes));
                carried = keccak256(data) == keccak256(evil);
            }
        }
        assertTrue(carried, "accepted: arbitrary outsider bytes ride in WalletFrozen.data");
    }

    // =================================================================== 6. council matrices

    address[5] internal members;

    function _council(uint8 size, uint8 threshold) internal {
        address[] memory list = new address[](size);
        for (uint256 i = 0; i < size; ++i) {
            members[i] = address(uint160(0x7000 + i));
            list[i] = members[i];
        }
        vm.prank(owner);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (list, threshold, 1 days))
        );
    }

    /// Random order and choice of votes from any member; after every vote the invariants hold:
    /// at most one payment, never after a rejection, rejection only when the threshold is out of
    /// reach, payment only with the threshold of approvals.
    function _hammer(uint8 size, uint8 threshold, uint256 seed) internal {
        _council(size, threshold);
        vm.prank(agent);
        (, bytes32 id) = wallet.pay(address(usdc), vendor, 150 * USDC, bytes32("h"));
        for (uint256 step = 0; step < 14; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            address m = members[r % size];
            bool approve = (r >> 8) & 1 == 1;
            vm.prank(m);
            if (approve) {
                try escalations.approve(id) { } catch { }
            } else {
                try escalations.reject(id) { } catch { }
            }
            EscalationCouncil.Escalation memory e = escalations.getEscalation(id);
            uint256 paid = usdc.balanceOf(vendor);
            assertLe(paid, 150 * USDC, "double payment");
            if (e.status == EscalationCouncil.Status.EXECUTED) {
                assertEq(paid, 150 * USDC);
                assertGe(e.approvals, threshold);
            } else {
                assertEq(paid, 0, "paid while not executed");
            }
            if (e.status == EscalationCouncil.Status.REJECTED) {
                assertGe(e.rejections, size - threshold + 1);
                assertLt(e.approvals, threshold, "rejected although the threshold was reached");
            }
            if (
                e.status == EscalationCouncil.Status.REJECTED
                    || e.status == EscalationCouncil.Status.EXECUTED
            ) {
                // closed means closed: every further vote reverts
                for (uint256 i = 0; i < size; ++i) {
                    vm.prank(members[i]);
                    vm.expectRevert();
                    escalations.approve(id);
                    vm.prank(members[i]);
                    vm.expectRevert();
                    escalations.reject(id);
                }
                return;
            }
        }
    }

    function testFuzz_6a_fiveMembersThresholdThree(uint256 seed) public {
        _hammer(5, 3, seed);
    }

    function testFuzz_6b_threeMembersThresholdTwo(uint256 seed) public {
        _hammer(3, 2, seed);
    }

    /// Exhaustive for 3 members, threshold 2: every order of every approve/reject pick.
    function test_6c_exhaustiveThreeOfTwo() public {
        uint256 holds;
        // choice mask: bit i = member i approves (1) or rejects (0); order: all 6 permutations
        uint8[3][6] memory perms =
            [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]];
        for (uint256 p = 0; p < 6; ++p) {
            for (uint256 mask = 0; mask < 8; ++mask) {
                _council(3, 2);
                vm.prank(agent);
                (, bytes32 id) = wallet.pay(address(usdc), vendor, 120 * USDC, bytes32("x"));
                ++holds;
                uint256 beforeVendor = usdc.balanceOf(vendor);
                for (uint256 k = 0; k < 3; ++k) {
                    address m = members[perms[p][k]];
                    vm.prank(m);
                    if ((mask >> perms[p][k]) & 1 == 1) {
                        try escalations.approve(id) { } catch { }
                    } else {
                        try escalations.reject(id) { } catch { }
                    }
                }
                EscalationCouncil.Escalation memory e = escalations.getEscalation(id);
                uint256 paid = usdc.balanceOf(vendor) - beforeVendor;
                if (e.status == EscalationCouncil.Status.REJECTED) {
                    assertEq(paid, 0, "paid after REJECTED");
                }
                if (e.status == EscalationCouncil.Status.EXECUTED) {
                    assertEq(paid, 120 * USDC, "double or partial payment");
                }
                // every pick order closes the hold one way or the other
                assertTrue(
                    e.status == EscalationCouncil.Status.EXECUTED
                        || e.status == EscalationCouncil.Status.REJECTED,
                    "left open although all three voted"
                );
                vm.warp(block.timestamp + 25 hours); // keep the agent's rolling limits clear
            }
        }
        assertEq(holds, 48);
    }

    /// ATTACK: vote, change the council under the hold, then try to finish it. Defence expected:
    /// nothing is paid and the earlier votes do not carry over.
    function test_6d_councilChangeMidHold_withVotesAlreadyCast() public {
        _council(3, 2);
        vm.prank(agent);
        (, bytes32 id) = wallet.pay(address(usdc), vendor, 150 * USDC, bytes32("m"));
        vm.prank(members[0]);
        escalations.approve(id);
        vm.prank(members[1]);
        escalations.reject(id);
        _council(3, 1); // same people, new version, lower threshold
        vm.prank(members[2]);
        escalations.approve(id); // settles INVALIDATED
        assertEq(usdc.balanceOf(vendor), 0, "ATTACK WORKS: a stale hold paid under a new council");
        EscalationCouncil.Escalation memory e = escalations.getEscalation(id);
        assertEq(uint8(e.status), uint8(EscalationCouncil.Status.INVALIDATED));
        vm.prank(members[0]);
        vm.expectRevert();
        escalations.approve(id);
    }

    // =================================================================== 7. queue epoch

    /// A queued id of an old epoch can never run.
    function test_7a_oldEpochIdsAreDead() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (6 days));
        vm.prank(owner);
        wallet.schedule(data);
        _cancelAll(); // epoch 1
        vm.warp(block.timestamp + DELAY);
        assertFalse(_tryExecute(1, data), "an old-epoch queue entry ran");
    }

    // =================================================================== 8. gas and cancelRecovery

    /// The party that completes a cancel picks its own transaction gas limit. Whenever the final
    /// cancel step succeeds, the recovery has ended AND the queue must be wiped: a tuned gas limit
    /// must never end the recovery while the thief's queued drain stays alive.
    function _sweepCancelRecovery(bool guardianFinishes) internal returns (uint256 successes) {
        _arm();
        vm.prank(owner);
        wallet.schedule(_drain()); // nonce 1
        _recover();
        // The first side cancels with normal gas.
        if (guardianFinishes) {
            vm.prank(owner);
            guardianModule.cancelRecovery(address(wallet));
        } else {
            vm.prank(guardianC);
            guardianModule.cancelRecovery(address(wallet));
        }
        address finisher = guardianFinishes ? guardianC : owner;
        bytes memory call_ = abi.encodeCall(GuardianModule.cancelRecovery, (address(wallet)));

        // Coarse pass to find the smallest gas limit that lets the call succeed, then every single
        // gas value around it (where an out-of-gas inner call could be swallowed), then a wide
        // pass up to a few hundred thousand.
        uint256 low = 20_000;
        for (; low < 400_000; low += 500) {
            uint256 s = vm.snapshotState();
            vm.prank(finisher);
            (bool ok,) = address(guardianModule).call{ gas: low }(call_);
            vm.revertToState(s);
            if (ok) break;
        }
        // A plain `forge test` keeps a narrow every-gas window and a coarse wide pass (the full
        // sweep holds too much memory without --isolate). The full one:
        //   CANCEL_GAS_SWEEP=true forge test --match-test test_8 --isolate --gas-limit 9223372036854775807
        bool full = vm.envOr("CANCEL_GAS_SWEEP", false);
        uint256 fineEnd = full ? low + 8_000 : low + 1_200;
        for (uint256 g = low - 300; g < fineEnd; ++g) {
            successes += _tryGas(finisher, call_, g);
        }
        for (uint256 g = fineEnd; g < 400_000; g += full ? 97 : 4_001) {
            successes += _tryGas(finisher, call_, g);
        }
    }

    function _tryGas(address finisher, bytes memory call_, uint256 g) internal returns (uint256) {
        uint256 s = vm.snapshotState();
        vm.prank(finisher);
        (bool ok,) = address(guardianModule).call{ gas: g }(call_);
        uint256 one;
        if (ok) {
            one = 1;
            assertEq(wallet.queueEpoch(), 1, "cancel ended the recovery but left the queue alive");
            (, uint64 eta,,,,) = guardianModule.recoveries(address(wallet));
            assertEq(eta, 0, "the recovery did not end");
        }
        vm.revertToState(s);
        return one;
    }

    function test_8a_noGasLimitEndsTheRecoveryWithoutWipingTheQueue_guardianFinishes() public {
        assertGt(_sweepCancelRecovery(true), 0, "the sweep never reached a successful cancel");
    }

    function test_8b_noGasLimitEndsTheRecoveryWithoutWipingTheQueue_ownerFinishes() public {
        assertGt(_sweepCancelRecovery(false), 0, "the sweep never reached a successful cancel");
    }
}
