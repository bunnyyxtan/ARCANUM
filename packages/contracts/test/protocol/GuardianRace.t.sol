// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import {
    AgentConfig,
    AgentLimits,
    Reason,
    TokenConfig
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice 6-decimal token whose transfer to `feeRecipient` misbehaves in a chosen way.
contract MisbehavingFeeToken is ERC20 {
    enum Mode {
        NORMAL,
        REVERT,
        HALF,
        GARBAGE
    }

    Mode public mode;
    address public feeRecipient;

    constructor() ERC20("Odd", "ODD") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function set(Mode mode_, address feeRecipient_) external {
        mode = mode_;
        feeRecipient = feeRecipient_;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        if (to == feeRecipient) {
            if (mode == Mode.REVERT) revert("blocked");
            if (mode == Mode.HALF) {
                _transfer(msg.sender, to, value / 2);
                return true;
            }
            if (mode == Mode.GARBAGE) {
                _transfer(msg.sender, to, value);
                assembly {
                    mstore(0, 0x07)
                    return(31, 1)
                }
            }
        }
        return super.transfer(to, value);
    }
}

/// @notice The guardian race closer (queue cancel-all, owner delay tied to the recovery delay),
///         the oracle-freeze exception, the fee leg, and the small hardening items.
contract GuardianRaceTest is ArcanumBase {
    address internal thief = address(0xBAD1);
    uint256 internal constant RECOVERY = 3 days;
    uint256 internal constant DELAY = 4 days; // recovery delay + 1 day, the shortest allowed

    MisbehavingFeeToken internal odd;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    /// Guardians (2 of 3, 3 day recovery), a 1 USDC instant allowance, and the delay armed last,
    /// the way the create flow does it.
    function _arm() internal {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, RECOVERY);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();
    }

    function _cancelAll() internal {
        vm.prank(guardianA);
        guardianModule.cancelQueued(address(wallet));
        vm.prank(guardianB);
        guardianModule.cancelQueued(address(wallet));
    }

    function _recover(address candidate) internal {
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), candidate);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), candidate);
    }

    function _recoveryEta() internal view returns (uint64 eta) {
        (, eta,,,,) = guardianModule.recoveries(address(wallet));
    }

    // ------------------------------------------------ coupling: owner delay vs recovery delay

    function test_minOwnerDelayIsRecoveryDelayPlusADay() public {
        assertEq(guardianModule.minOwnerDelay(address(wallet)), 0);
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 5 days);
        assertEq(guardianModule.minOwnerDelay(address(wallet)), 6 days);
        _configureGuardians(new address[](0), 0, 0);
        vm.stopPrank();
        assertEq(guardianModule.minOwnerDelay(address(wallet)), 0);
    }

    function test_ownerDelayBelowTheCouplingIsRefusedWhileGuardiansExist() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, RECOVERY);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(RECOVERY + 1 days - 1);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(1 hours);
        wallet.setOwnerDelay(RECOVERY + 1 days);
        vm.stopPrank();
        assertEq(wallet.ownerDelay(), DELAY);
    }

    function test_withoutGuardiansTheShortDelayStillWorks() public {
        vm.prank(owner);
        wallet.setOwnerDelay(1 hours);
        assertEq(wallet.ownerDelay(), 1 hours);
    }

    function test_guardianConfigRefusedWhenItBreaksTheCoupling() public {
        _arm();
        // The wallet itself is the caller of configure (through ownerCall or a matured action).
        vm.startPrank(address(wallet));
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardianModule.configure(_guardians(), 2, DELAY); // would leave no day of margin
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardianModule.configure(_guardians(), 2, DELAY + 1 days);
        guardianModule.configure(_guardians(), 2, DELAY - 1 days); // exactly the margin
        // Switching guardians off is never blocked.
        guardianModule.configure(new address[](0), 0, 0);
        vm.stopPrank();
    }

    function test_guardianConfigIsFreeWhileTheDelayIsOff() public {
        // The longest recovery delay (29 days) still leaves room for an owner delay (30 days).
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 29 days);
        assertEq(guardianModule.minOwnerDelay(address(wallet)), 30 days);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(30 days);
        vm.stopPrank();
        assertEq(wallet.ownerDelay(), 30 days);

        // One second more is refused outright, so the trap of an impossible delay cannot exist.
        vm.prank(address(wallet));
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardianModule.configure(_guardians(), 2, 29 days + 1);
    }

    function test_queuedShorteningBelowTheCouplingFailsAtExecute() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (2 days));
        vm.prank(owner);
        wallet.schedule(data);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.execute(1, data);
        assertEq(wallet.ownerDelay(), DELAY);
    }

    // ------------------------------------------------ cancel-all

    function test_cancelAllNeedsTheThresholdThenWipesTheQueue() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 5 * USDC));
        vm.prank(owner);
        (bytes32 id,) = wallet.schedule(data);

        vm.prank(guardianA);
        guardianModule.cancelQueued(address(wallet));
        assertGt(wallet.queuedEta(id), 0, "one vote is not enough");
        assertEq(wallet.queueEpoch(), 0);

        vm.expectEmit(address(wallet));
        emit ArcanumWallet.QueueCancelled(1);
        vm.prank(guardianB);
        guardianModule.cancelQueued(address(wallet));
        assertEq(wallet.queueEpoch(), 1);

        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
    }

    function test_cancelAllWorksAgainAfterTheFirstOne() public {
        _arm();
        for (uint256 round = 1; round <= 3; ++round) {
            vm.prank(owner);
            wallet.schedule(abi.encodeCall(ArcanumWallet.setOwnerDelay, (0)));
            _cancelAll();
            assertEq(wallet.queueEpoch(), round, "every round moves the epoch");
        }
    }

    function test_cancelAllRules() public {
        _arm();
        vm.prank(stranger);
        vm.expectRevert(GuardianModule.NotGuardian.selector);
        guardianModule.cancelQueued(address(wallet));
        vm.prank(owner);
        vm.expectRevert(GuardianModule.NotGuardian.selector);
        guardianModule.cancelQueued(address(wallet));

        vm.startPrank(guardianA);
        guardianModule.cancelQueued(address(wallet));
        vm.expectRevert(GuardianModule.AlreadyVoted.selector);
        guardianModule.cancelQueued(address(wallet));
        // Only the guardian module can move the epoch.
        vm.expectRevert(ArcanumWallet.NotGuardian.selector);
        wallet.cancelQueued();
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotGuardian.selector);
        wallet.cancelQueued();
    }

    function test_cancelAllBlocksNothingTheOwnerCanQueueAgain() public {
        _arm();
        _cancelAll();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (5 days));
        vm.prank(owner);
        (bytes32 id,) = wallet.schedule(data);
        assertGt(wallet.queuedEta(id), 0);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(1, data);
        assertEq(wallet.ownerDelay(), 5 days);
    }

    // ------------------------------------------------ the race, adversarially

    /// What a thief with the owner key queues: drain, drop the delay, drop the guardians, swap in
    /// a guardian module with none, hand the wallet to a second key. Then 20 spam actions.
    /// Uses queue nonces `first` .. `first + 24`.
    function _thiefQueue() internal returns (bytes[] memory calls) {
        GuardianModule other = new GuardianModule();
        bytes32 kind = wallet.GUARDIAN_MODULE();
        vm.prank(timelock);
        factory.setApproved(kind, address(other), true);

        calls = new bytes[](5);
        calls[0] = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        calls[1] = abi.encodeCall(ArcanumWallet.setOwnerDelay, (0));
        calls[2] = abi.encodeCall(
            ArcanumWallet.ownerCall,
            (
                address(guardianModule),
                abi.encodeCall(GuardianModule.configure, (new address[](0), 0, 0))
            )
        );
        calls[3] = abi.encodeCall(ArcanumWallet.rotateModule, (kind, address(other)));
        calls[4] = abi.encodeCall(ArcanumWallet.transferOwnership, (address(0xBAD2)));
        vm.startPrank(owner); // the thief holds the owner key
        for (uint256 i = 0; i < calls.length; ++i) {
            wallet.schedule(calls[i]);
        }
        for (uint256 i = 0; i < 20; ++i) {
            wallet.schedule(abi.encodeCall(ArcanumWallet.setOwnerDelay, (30 days)));
        }
        vm.stopPrank();
    }

    function _thiefRequeue() internal returns (bytes[] memory calls) {
        calls = new bytes[](3);
        calls[0] = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        calls[1] = abi.encodeCall(ArcanumWallet.setOwnerDelay, (0));
        calls[2] = abi.encodeCall(
            ArcanumWallet.ownerCall,
            (
                address(guardianModule),
                abi.encodeCall(GuardianModule.configure, (new address[](0), 0, 0))
            )
        );
        vm.startPrank(owner);
        for (uint256 i = 0; i < calls.length; ++i) {
            wallet.schedule(calls[i]);
        }
        vm.stopPrank();
    }

    function _assertDead(bytes[] memory calls, uint256 firstNonce) internal {
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.expectRevert(ArcanumWallet.NotQueued.selector);
            wallet.execute(firstNonce + i, calls[i]);
        }
    }

    /// Guardians react inside the day of margin: recovery lands before anything the thief queued
    /// matures, and recovery wipes the queue.
    function test_recoveryStartedInsideTheMarginBeatsTheQueue() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        bytes[] memory calls = _thiefQueue();

        vm.warp(t0 + 1 days - 1 hours);
        _recover(address(0xC0FFEE));
        uint64 eta = _recoveryEta();
        assertLt(eta, t0 + DELAY, "recovery lands before the first queued action");

        // The thief keeps queueing after the votes: those mature even later.
        bytes memory late = abi.encodeCall(ArcanumWallet.setOwnerDelay, (0));
        vm.prank(owner);
        wallet.schedule(late); // nonce 26

        vm.warp(eta);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), address(0xC0FFEE));

        vm.warp(t0 + 2 * DELAY);
        _assertDead(calls, 1);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(26, late);
        assertEq(usdc.balanceOf(thief), 0);
    }

    /// Guardians notice late, when the first queued items are about to mature: cancel-all wipes
    /// them, the thief re-queues, and the recovery started at the same time still lands first.
    function test_cancelAllThenRequeueStillLosesToRecovery() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        bytes[] memory first = _thiefQueue();

        vm.warp(t0 + DELAY - 1 hours);
        _cancelAll();
        uint256 t1 = vm.getBlockTimestamp();
        _recover(address(0xC0FFEE));
        uint64 eta = _recoveryEta();
        assertEq(eta, t1 + RECOVERY);
        assertEq(wallet.queueEpoch(), 1);

        bytes[] memory again = _thiefRequeue(); // nonces 26 .. 28, mature at t1 + DELAY

        // The first batch is dead even though it is past its eta (the recovery is not due yet).
        vm.warp(t0 + DELAY + 1);
        assertLt(vm.getBlockTimestamp(), eta, "recovery not due yet");
        _assertDead(first, 1);

        // The thief's one remaining move before recovery: the instant allowance drip.
        vm.prank(owner);
        wallet.withdraw(address(usdc), thief, 1 * USDC);

        vm.warp(eta);
        guardianModule.executeRecovery(address(wallet));
        vm.warp(t1 + DELAY + 1);
        _assertDead(again, 26);
        assertEq(usdc.balanceOf(thief), 1 * USDC, "only the allowance drip got out");
        assertEq(wallet.owner(), address(0xC0FFEE));
    }

    /// Cancel-all without a recovery: everything queued before it is dead, and what the thief
    /// queues after it matures a full delay later, which gives guardians time to cancel again.
    function test_cancelAllTwiceKeepsWipingTheRequeue() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        bytes[] memory first = _thiefQueue();
        vm.warp(t0 + DELAY - 1 hours);
        _cancelAll();
        bytes[] memory second = _thiefRequeue(); // 26 .. 28
        vm.warp(block.timestamp + DELAY - 1 hours);
        _cancelAll();
        vm.warp(block.timestamp + 2 hours);
        _assertDead(first, 1);
        _assertDead(second, 26);
        assertEq(usdc.balanceOf(thief), 0);
    }

    /// The thief cannot loosen the coupling first: shortening and dropping guardians are queued.
    function test_thiefCannotDropTheDelayOrGuardiansDirectly() public {
        _arm();
        vm.startPrank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setOwnerDelay(0);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector); // below the coupling
        wallet.setOwnerDelay(2 days);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        _configureGuardians(new address[](0), 0, 0);
        vm.stopPrank();
    }

    /// Residual risk, stated plainly: the owner key plus one guardian can cancel a recovery.
    function test_residual_ownerPlusOneGuardianCancelsARecovery() public {
        _arm();
        _recover(address(0xC0FFEE));
        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet));
        vm.expectRevert(GuardianModule.NoRecovery.selector);
        guardianModule.executeRecovery(address(wallet));
    }

    // ------------------------------------------------ a due recovery goes first

    function test_maturedRecoveryBlocksQueuedExecutionUntilItLands() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (5 days));
        vm.prank(owner);
        wallet.schedule(data);
        _recover(address(0xC0FFEE));
        assertFalse(guardianModule.maturedRecovery(address(wallet)), "not due yet");

        // Both the recovery and the queued action are due; the action may not go first.
        vm.warp(block.timestamp + DELAY);
        assertTrue(guardianModule.maturedRecovery(address(wallet)));
        vm.expectRevert(ArcanumWallet.RecoveryMatured.selector);
        wallet.execute(1, data);

        // Anyone can land the recovery, which wipes the queue.
        vm.prank(stranger);
        guardianModule.executeRecovery(address(wallet));
        assertFalse(guardianModule.maturedRecovery(address(wallet)));
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
    }

    /// The tie the audit found: guardians vote at the very end of the margin, so the recovery is
    /// due at the same second the thief's drain matures. The drain cannot run first.
    function test_theTieAtTheEndOfTheMarginGoesToTheRecovery() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        bytes memory dropGuardians = abi.encodeCall(
            ArcanumWallet.ownerCall,
            (
                address(guardianModule),
                abi.encodeCall(GuardianModule.configure, (new address[](0), 0, 0))
            )
        );
        vm.startPrank(owner);
        wallet.schedule(drain);
        wallet.schedule(dropGuardians);
        vm.stopPrank();

        vm.warp(t0 + 1 days); // the last second of the margin
        _recover(address(0xC0FFEE));
        assertEq(_recoveryEta(), t0 + DELAY, "recovery is due at the same second as the queue");

        vm.warp(t0 + DELAY);
        vm.expectRevert(ArcanumWallet.RecoveryMatured.selector);
        wallet.execute(1, drain);
        vm.expectRevert(ArcanumWallet.RecoveryMatured.selector);
        wallet.execute(2, dropGuardians);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), address(0xC0FFEE));
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        assertEq(usdc.balanceOf(thief), 0);
        assertEq(usdc.balanceOf(address(wallet)), 10_000 * USDC);
    }

    /// A due but never executed recovery also beats an action that matures later.
    function test_aDueRecoveryNobodyExecutedStillBeatsALaterAction() public {
        _arm();
        uint256 t0 = vm.getBlockTimestamp();
        _recover(address(0xC0FFEE)); // due at t0 + 3 days
        vm.warp(t0 + 2 days);
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        vm.prank(owner);
        wallet.schedule(drain); // matures at t0 + 6 days
        vm.warp(t0 + 7 days); // nobody ran the recovery in the meantime
        vm.expectRevert(ArcanumWallet.RecoveryMatured.selector);
        wallet.execute(1, drain);
        guardianModule.executeRecovery(address(wallet));
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        assertEq(usdc.balanceOf(thief), 0);
    }

    /// The guard can never lock the queue for good: a due recovery can always be executed by
    /// anyone, or cancelled by the owner plus one guardian, and replacing the guardians retires it.
    function test_theGuardCannotLockTheQueueForGood() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (5 days));
        vm.prank(owner);
        wallet.schedule(data);
        _recover(address(0xC0FFEE));
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.RecoveryMatured.selector);
        wallet.execute(1, data);

        // Owner plus one guardian cancel the due recovery: the guard lifts (the old queue is wiped
        // with it) and the owner can queue and run again.
        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet));
        assertFalse(guardianModule.maturedRecovery(address(wallet)));
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
        vm.prank(owner);
        wallet.schedule(data); // nonce 2
        vm.warp(block.timestamp + DELAY);
        wallet.execute(2, data);
        assertEq(wallet.ownerDelay(), 5 days);

        // A new guardian set retires a recovery of the old one.
        _recover(address(0xC0FFEE));
        vm.warp(block.timestamp + 5 days);
        assertTrue(guardianModule.maturedRecovery(address(wallet)));
        vm.prank(address(wallet));
        guardianModule.configure(_guardians(), 2, 2 days);
        assertFalse(guardianModule.maturedRecovery(address(wallet)));
    }

    /// Cancel-all has no committed time like a recovery: it works when the votes land before the
    /// action matures, exactly like a veto, and a tie at the eta stays a same-block race.
    function test_cancelAllBeforeTheEtaWins_sameAsAVeto() public {
        _arm();
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        vm.prank(owner);
        wallet.schedule(drain);
        vm.warp(block.timestamp + DELAY - 1);
        _cancelAll();
        vm.warp(block.timestamp + 1);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
    }

    // ------------------------------------------------ oracle-origin freeze

    function _oracleFreeze() internal {
        vm.prank(address(oracle));
        wallet.triggerFreeze("score");
    }

    function test_ownerClearsAnOracleFreezeAtOnceUnderTheDelay() public {
        _arm();
        _oracleFreeze();
        assertTrue(wallet.frozen());
        assertTrue(wallet.oracleFrozen());
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotOwner.selector);
        wallet.unfreeze();
        vm.prank(owner);
        wallet.unfreeze();
        assertFalse(wallet.frozen());
        assertFalse(wallet.oracleFrozen());
    }

    function test_guardianFreezeStillNeedsTheDelay() public {
        _arm();
        vm.prank(guardianA);
        guardianModule.freeze(address(wallet), "x");
        assertFalse(wallet.oracleFrozen());
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
        bytes memory data = abi.encodeCall(ArcanumWallet.unfreeze, ());
        vm.prank(owner);
        wallet.schedule(data);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(1, data);
        assertFalse(wallet.frozen());
    }

    function test_guardianFreezeOnTopOfAnOracleFreezeUpgradesIt() public {
        _arm();
        _oracleFreeze();
        vm.prank(guardianA);
        guardianModule.freeze(address(wallet), "x");
        assertTrue(wallet.frozen());
        assertFalse(wallet.oracleFrozen(), "now a guardian freeze too");
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
    }

    function test_oracleFreezeOnTopOfAGuardianFreezeNeverDowngradesIt() public {
        _arm();
        vm.prank(guardianA);
        guardianModule.freeze(address(wallet), "x");
        _oracleFreeze();
        assertFalse(wallet.oracleFrozen());
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
    }

    function test_ownerFreezeOnTopOfAnOracleFreezeUpgradesIt() public {
        _arm();
        _oracleFreeze();
        vm.prank(owner);
        wallet.freeze("mine");
        assertFalse(wallet.oracleFrozen());
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
    }

    function test_afterAnOracleUnfreezeANewGuardianFreezeNeedsTheDelayAgain() public {
        _arm();
        _oracleFreeze();
        vm.prank(owner);
        wallet.unfreeze();
        vm.prank(guardianB);
        guardianModule.freeze(address(wallet), "x");
        assertFalse(wallet.oracleFrozen());
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
    }

    // ------------------------------------------------ cancelling a recovery wipes the queue

    function test_cancellingARecoveryAlsoWipesTheOwnersQueue() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (5 days));
        vm.prank(owner);
        wallet.schedule(data);
        _recover(address(0xC0FFEE));

        // One side alone changes nothing: the queue is still there.
        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        assertEq(wallet.queueEpoch(), 0);

        vm.expectEmit(address(wallet));
        emit ArcanumWallet.QueueCancelled(1);
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet));
        assertEq(wallet.queueEpoch(), 1);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
    }

    /// An honest owner and a guardian who cancel a rogue recovery lose only the owner's queue; the
    /// owner can queue again at once.
    function test_honestCancelOfARogueRecoveryCostsOnlyTheQueue() public {
        _arm();
        bytes memory data = abi.encodeCall(ArcanumWallet.setOwnerDelay, (5 days));
        vm.prank(owner);
        wallet.schedule(data);
        _recover(address(0xC0FFEE));
        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianA);
        guardianModule.cancelRecovery(address(wallet));

        assertEq(wallet.owner(), owner);
        vm.prank(owner);
        wallet.schedule(data); // nonce 2
        vm.warp(block.timestamp + DELAY);
        wallet.execute(2, data);
        assertEq(wallet.ownerDelay(), 5 days);
    }

    /// The wallet may have rotated to another guardian module; the old module's cancel must still
    /// succeed (the wallet refuses cancelQueued from it) and must not revert.
    function test_cancelRecoveryStillWorksAfterTheWalletRotatedAwayFromTheModule() public {
        _arm();
        _recover(address(0xC0FFEE));
        GuardianModule other = new GuardianModule();
        bytes32 kind = wallet.GUARDIAN_MODULE();
        vm.prank(timelock);
        factory.setApproved(kind, address(other), true);
        vm.prank(address(wallet)); // a matured queued rotation
        wallet.rotateModule(kind, address(other));

        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet)); // must not revert
        assertEq(wallet.queueEpoch(), 0, "the wallet ignored the call from the old module");
        vm.expectRevert(GuardianModule.NoRecovery.selector);
        guardianModule.executeRecovery(address(wallet));
    }

    // ------------------------------------------------ oracle freeze cooldown

    function _score() internal {
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(oracle),
                address(wallet),
                uint256(900),
                oracle.scoreNonce(address(wallet)),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(oracleKey, MessageHashUtils.toEthSignedMessageHash(digest));
        oracle.submitScore(address(wallet), 900, deadline, abi.encodePacked(r, s, v));
    }

    function test_oracleCooldown_blocksARefreezeForAnHour_thenAllowsIt() public {
        _arm();
        _score();
        oracle.triggerFreeze(address(wallet), "a");
        assertTrue(wallet.frozen());
        vm.prank(owner);
        wallet.unfreeze();

        _score();
        vm.expectRevert(AnomalyOracle.FreezeCooldown.selector);
        oracle.triggerFreeze(address(wallet), "b");
        vm.warp(block.timestamp + oracle.FREEZE_COOLDOWN() - 1);
        vm.expectRevert(AnomalyOracle.FreezeCooldown.selector);
        oracle.triggerFreeze(address(wallet), "b");
        vm.warp(block.timestamp + 1);
        oracle.triggerFreeze(address(wallet), "b");
        assertTrue(wallet.frozen());
    }

    /// A trigger on a wallet a guardian already froze freezes nothing, so it starts no cooldown.
    function test_oracleCooldown_notStartedByANoOpTrigger() public {
        _arm();
        vm.prank(guardianA);
        guardianModule.freeze(address(wallet), "x");
        _score();
        oracle.triggerFreeze(address(wallet), "no-op");
        assertEq(oracle.lastFreezeAt(address(wallet)), 0, "nothing was frozen by the oracle");

        // Guardian freeze cleared through the delay; the oracle can then freeze at once.
        bytes memory data = abi.encodeCall(ArcanumWallet.unfreeze, ());
        vm.prank(owner);
        wallet.schedule(data);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(1, data);
        _score();
        oracle.triggerFreeze(address(wallet), "real");
        assertTrue(wallet.frozen());
        assertEq(oracle.lastFreezeAt(address(wallet)), block.timestamp);
    }

    // ------------------------------------------------ zero instant allowance (owner option)

    function test_zeroAllowanceMakesEveryOwnerWithdrawalVetoable() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, RECOVERY);
        wallet.setOwnerDelay(DELAY); // no allowance set at all
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(address(usdc), owner, 1);
        bytes memory data = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), owner, 9 * USDC));
        (bytes32 id,) = wallet.schedule(data);
        vm.stopPrank();
        vm.prank(guardianA);
        guardianModule.veto(address(wallet), id);
        vm.prank(guardianB);
        guardianModule.veto(address(wallet), id);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
    }

    // ------------------------------------------------ fee leg never blocks the payment

    function _oddToken(MisbehavingFeeToken.Mode mode) internal {
        odd = new MisbehavingFeeToken();
        odd.set(mode, treasury);
        odd.mint(address(wallet), 10_000 * USDC);
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(odd), 0, 0, tiers);
        vm.startPrank(owner);
        wallet.setToken(
            address(odd),
            TokenConfig({
                enabled: true,
                perTx: 500 * USDC,
                daily: 1_000 * USDC,
                monthly: 5_000 * USDC,
                escalationAbove: 0
            })
        );
        wallet.setAgentLimits(
            agent,
            address(odd),
            AgentLimits({ perTx: 300 * USDC, daily: 600 * USDC, monthly: 3_000 * USDC })
        );
        vm.stopPrank();
    }

    function _payOdd(uint256 amount) internal {
        vm.prank(agent);
        wallet.pay(address(odd), vendor, amount, bytes32("m"));
    }

    function test_feeLegRevertDoesNotBlockThePayment() public {
        _oddToken(MisbehavingFeeToken.Mode.REVERT);
        _payOdd(100 * USDC);
        assertEq(odd.balanceOf(vendor), 100 * USDC);
        assertEq(odd.balanceOf(treasury), 0);
        (uint256 day,) = wallet.agentSpent(agent, address(odd));
        assertEq(day, 100 * USDC, "no fee counted");
    }

    function test_feeLegGarbageReturnDataDoesNotBlockThePayment() public {
        _oddToken(MisbehavingFeeToken.Mode.GARBAGE);
        _payOdd(100 * USDC);
        assertEq(odd.balanceOf(vendor), 100 * USDC);
        // 0.3% of 100 USDC moved even though the token's answer was garbage: it is counted.
        assertEq(odd.balanceOf(treasury), 300_000);
        (uint256 day,) = wallet.agentSpent(agent, address(odd));
        assertEq(day, 100 * USDC + 300_000);
    }

    function test_feeLegThatMovesLessThanQuotedStillPaysAndCountsWhatMoved() public {
        _oddToken(MisbehavingFeeToken.Mode.HALF);
        _payOdd(100 * USDC);
        assertEq(odd.balanceOf(vendor), 100 * USDC);
        assertEq(odd.balanceOf(treasury), 150_000);
        (uint256 day,) = wallet.agentSpent(agent, address(odd));
        assertEq(day, 100 * USDC + 150_000);
    }

    function test_normalFeeLegStillCharges() public {
        _oddToken(MisbehavingFeeToken.Mode.NORMAL);
        _payOdd(100 * USDC);
        assertEq(odd.balanceOf(treasury), 300_000);
    }

    // ------------------------------------------------ no council, payment above the line

    function test_payAboveTheLineWithNoCouncilIsDeniedWithAReason() public {
        // Fresh wallet: escalation line set, council never configured.
        ArcanumWallet fresh = ArcanumWallet(factory.createWallet(owner, bytes32("fresh")));
        usdc.mint(address(fresh), 1_000 * USDC);
        vm.startPrank(owner);
        fresh.setToken(
            address(usdc),
            TokenConfig({
                enabled: true,
                perTx: 500 * USDC,
                daily: 1_000 * USDC,
                monthly: 5_000 * USDC,
                escalationAbove: 100 * USDC
            })
        );
        fresh.setAgent(
            agent,
            AgentConfig({
                active: true,
                validAfter: 0,
                validUntil: 0,
                categories: type(uint256).max,
                allowlistOnly: false
            })
        );
        fresh.setAgentLimits(
            agent,
            address(usdc),
            AgentLimits({ perTx: 300 * USDC, daily: 600 * USDC, monthly: 3_000 * USDC })
        );
        vm.stopPrank();
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                ArcanumWallet.PaymentDenied.selector, Reason.ESCALATION_THRESHOLD
            )
        );
        fresh.pay(address(usdc), vendor, 200 * USDC, bytes32("m"));
    }

    // ------------------------------------------------ oracle signer is never the admin

    function test_oracleSignerCanNeverBeTheOracleOwner() public {
        vm.expectRevert(AnomalyOracle.SignerIsOwner.selector);
        new AnomalyOracle(timelock, timelock, 1 days);
        vm.prank(timelock);
        vm.expectRevert(AnomalyOracle.SignerIsOwner.selector);
        oracle.setSigner(timelock);
        vm.prank(timelock);
        oracle.setSigner(address(0x5160));
        assertEq(oracle.oracleSigner(), address(0x5160));
    }

    function test_oracleOwnershipCanNeverMoveToTheSigner() public {
        address signer = oracle.oracleSigner();
        vm.prank(timelock);
        oracle.transferOwnership(signer); // starting a transfer is harmless
        vm.prank(signer);
        vm.expectRevert(AnomalyOracle.SignerIsOwner.selector);
        oracle.acceptOwnership();
        assertEq(oracle.owner(), timelock);

        // An ordinary hand-over to a different address still works.
        vm.prank(timelock);
        oracle.transferOwnership(address(0x5AFE));
        vm.prank(address(0x5AFE));
        oracle.acceptOwnership();
        assertEq(oracle.owner(), address(0x5AFE));
    }
}
