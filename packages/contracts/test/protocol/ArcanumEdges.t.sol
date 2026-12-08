// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { SSTORE2 } from "@solady/utils/SSTORE2.sol";

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { ArcanumFactory } from "../../src/protocol/ArcanumFactory.sol";
import {
    TransferAuthorizationAdapter
} from "../../src/protocol/adapters/TransferAuthorizationAdapter.sol";
import {
    AgentConfig,
    AgentLimits,
    ISignatureAdapter,
    Reason,
    TokenConfig,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase, StaticHook } from "./ArcanumBase.sol";

/// @notice Input checks and error paths across the protocol contracts.
contract ArcanumEdgesTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    function _denied(Reason reason) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, reason);
    }

    // ---------------------------------------------------------------- wallet configuration

    function test_setTokenRejectsBadLimits() public {
        vm.startPrank(owner);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setToken(address(usdc), TokenConfig(true, 0, 1, 1, 0));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setToken(address(usdc), TokenConfig(true, 10, 5, 10, 0));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setToken(address(usdc), TokenConfig(true, 10, 10, 5, 0));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setToken(address(usdc), TokenConfig(true, 10, 10, 10, 10));
        vm.expectRevert(ArcanumWallet.NotContract.selector);
        wallet.setToken(address(0x1234), TokenConfig(true, 10, 10, 10, 0));
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotOwner.selector);
        wallet.setToken(address(usdc), TokenConfig(false, 0, 0, 0, 0));
    }

    function test_setTokenLooserEscalationIsDelayed() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setToken(address(usdc), TokenConfig(true, 500 * USDC, 1_000 * USDC, 5_000 * USDC, 0));
        wallet.setToken(
            address(usdc), TokenConfig(true, 500 * USDC, 1_000 * USDC, 5_000 * USDC, 50 * USDC)
        );
        vm.stopPrank();
        assertEq(wallet.tokenConfig(address(usdc)).escalationAbove, 50 * USDC);
    }

    function test_setAgentRejectsBadInput() public {
        AgentConfig memory ok = AgentConfig(true, 0, 0, 1, false);
        vm.startPrank(owner);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setAgent(address(0), ok);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setAgent(owner, ok);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setAgent(agentTwo, AgentConfig(false, 0, 0, 1, false));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setAgent(agentTwo, AgentConfig(true, 100, 50, 1, false));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setAgentLimits(agentTwo, address(usdc), AgentLimits(10, 5, 10));
        vm.stopPrank();
    }

    function test_agentNotYetValid() public {
        vm.prank(owner);
        wallet.setAgent(agentTwo, AgentConfig(true, uint40(block.timestamp + 1 hours), 0, 1, false));
        (, bool valid) = wallet.agentConfig(agentTwo);
        assertFalse(valid);
        assertEq(wallet.agentLimits(agentTwo, address(usdc)).perTx, 0);
    }

    function test_hookManagement() public {
        StaticHook hook = new StaticHook();
        vm.startPrank(owner);
        wallet.addHook(address(hook));
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.addHook(address(hook));
        for (uint256 i = 0; i < 7; ++i) {
            wallet.addHook(address(new StaticHook()));
        }
        address extra = address(new StaticHook());
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.addHook(extra);
        wallet.removeHook(address(hook));
        assertEq(wallet.hooks().length, 7);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.removeHook(address(hook));
        vm.stopPrank();
    }

    function test_hookEscalateAndFreeze() public {
        StaticHook hook = new StaticHook();
        vm.prank(owner);
        wallet.addHook(address(hook));
        hook.set(Verdict.ESCALATE, false);
        (Verdict verdict,) = _pay(agent, 10 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.ESCALATE));
        hook.set(Verdict.FREEZE, false);
        (verdict,) = _pay(agent, 10 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.FREEZE));
        assertTrue(wallet.frozen());
    }

    function test_rotateModules() public {
        bytes32 escalationKey = wallet.ESCALATION_MANAGER();
        bytes32 vendorKey = wallet.VENDOR_REGISTRY();
        bytes32 guardianKey = wallet.GUARDIAN_MODULE();
        EscalationCouncil nextEscalation = new EscalationCouncil();
        GuardianModule nextGuardians = new GuardianModule();
        // Only modules the factory approved can be installed.
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.rotateModule(escalationKey, address(nextEscalation));
        vm.startPrank(timelock);
        factory.setApproved(escalationKey, address(nextEscalation), true);
        factory.setApproved(guardianKey, address(nextGuardians), true);
        vm.stopPrank();
        vm.startPrank(owner);
        wallet.rotateModule(escalationKey, address(nextEscalation));
        wallet.rotateModule(vendorKey, address(vendors));
        wallet.rotateModule(guardianKey, address(nextGuardians));
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.rotateModule(keccak256("nope"), address(vendors));
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.rotateModule(vendorKey, address(0x1234));
        vm.stopPrank();
        assertEq(address(wallet.escalationManager()), address(nextEscalation));
        assertEq(address(wallet.guardianModule()), address(nextGuardians));
    }

    function test_flagsThresholdAndDelayDirections() public {
        vm.startPrank(owner);
        wallet.setFlags(true, true);
        wallet.setAnomalyFreezeThresholdBps(100);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setFlags(false, true);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setAnomalyFreezeThresholdBps(200);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setOwnerDelay(1 hours);
        wallet.setOwnerDelay(2 days);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(31 days);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setInstantAllowance(address(usdc), 2 * USDC);
        vm.stopPrank();
        assertEq(wallet.ownerDelay(), 2 days);
    }

    // ---------------------------------------------------------------- queue and ownership

    function test_queueErrors() public {
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.schedule("");
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        bytes memory data = abi.encodeCall(ArcanumWallet.unfreeze, ());
        (bytes32 id,) = wallet.schedule(data);
        wallet.cancel(id);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.cancel(id);
        vm.stopPrank();
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotOwner.selector);
        wallet.schedule(data);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotOwner.selector);
        wallet.cancel(id);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotGuardian.selector);
        wallet.vetoAction(id);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotGuardian.selector);
        wallet.recoverOwnership(stranger);
    }

    function test_failingScheduledCallBubbles() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        bytes memory data = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), owner, 0));
        wallet.schedule(data);
        vm.stopPrank();
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(ArcanumWallet.ZeroAmount.selector);
        wallet.execute(1, data);
    }

    function test_twoStepOwnership() public {
        address next = address(0x7777);
        vm.prank(owner);
        wallet.transferOwnership(next);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.acceptOwnership();
        vm.prank(next);
        wallet.acceptOwnership();
        assertEq(wallet.owner(), next);
        assertEq(wallet.pendingOwner(), address(0));
    }

    function test_guardianCannotAcceptOwnership() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        wallet.transferOwnership(guardianA);
        vm.stopPrank();
        vm.prank(guardianA);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.acceptOwnership();
    }

    function test_withdrawAndOwnerCallErrors() public {
        vm.startPrank(owner);
        vm.expectRevert(ArcanumWallet.ZeroAddress.selector);
        wallet.withdraw(address(usdc), address(0), 1);
        vm.expectRevert(ArcanumWallet.ZeroAmount.selector);
        wallet.withdraw(address(usdc), owner, 0);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.ownerCall(address(wallet), "");
        vm.expectRevert(ArcanumWallet.NotContract.selector);
        wallet.ownerCall(address(0x1234), "");
        vm.expectRevert(EscalationCouncil.InvalidCouncil.selector);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (new address[](0), 1, 1))
        );
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotOwner.selector);
        wallet.withdraw(address(usdc), stranger, 1);
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.freeze("x");
    }

    function test_paymentInputErrors() public {
        vm.startPrank(agent);
        vm.expectRevert(ArcanumWallet.ZeroAddress.selector);
        wallet.pay(address(usdc), address(0), 1, 0);
        vm.expectRevert(ArcanumWallet.ZeroAmount.selector);
        wallet.pay(address(usdc), vendor, 0, 0);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.pay(address(usdc), address(wallet), 1, 0);
        vm.expectRevert(_denied(Reason.TOKEN_DISABLED));
        wallet.pay(address(vendors), vendor, 1, 0);
        vm.stopPrank();
    }

    function test_walletMonthlyAndAgentMonthlyCaps() public {
        vm.startPrank(owner);
        wallet.setAgentLimits(agent, address(usdc), AgentLimits(300 * USDC, 600 * USDC, 600 * USDC));
        wallet.setToken(address(usdc), TokenConfig(true, 300 * USDC, 1_000 * USDC, 1_000 * USDC, 0));
        vm.stopPrank();
        _pay(agent, 300 * USDC);
        _pay(agent, 300 * USDC);
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(_denied(Reason.AGENT_MONTHLY_CAP));
        _pay(agent, 1 * USDC);

        vm.startPrank(owner);
        _addAgent(agentTwo);
        vm.stopPrank();
        _pay(agentTwo, 300 * USDC);
        _pay(agentTwo, 100 * USDC);
        vm.expectRevert(_denied(Reason.WALLET_MONTHLY_CAP));
        _pay(agentTwo, 1 * USDC);
    }

    function test_releaseForRemovedAgentIsDenied() public {
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(owner);
        wallet.removeAgent(agent);
        vm.prank(councilA);
        escalations.approve(id);
        vm.prank(councilB);
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 0);
        assertEq(
            uint8(escalations.getEscalation(id).status), uint8(EscalationCouncil.Status.DENIED)
        );
    }

    function test_onlyEscalationManagerReleases() public {
        vm.expectRevert(ArcanumWallet.NotEscalationManager.selector);
        wallet.releaseEscalated(bytes32(0), agent, address(usdc), vendor, 1, 0);
    }

    // ---------------------------------------------------------------- escalation manager

    function test_escalationLifecycleEdges() public {
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(stranger);
        vm.expectRevert(EscalationCouncil.NotCouncil.selector);
        escalations.approve(id);
        vm.prank(stranger);
        vm.expectRevert(EscalationCouncil.NotCouncil.selector);
        escalations.reject(id);
        vm.prank(councilA);
        escalations.approve(id);
        vm.prank(councilA);
        vm.expectRevert(EscalationCouncil.AlreadySigned.selector);
        escalations.approve(id);
        vm.expectRevert(EscalationCouncil.EscalationNotExpired.selector);
        escalations.sweepExpired(id);
        vm.warp(block.timestamp + 1 days);
        escalations.sweepExpired(id);
        vm.expectRevert(EscalationCouncil.EscalationNotPending.selector);
        escalations.approve(id);
        vm.expectRevert(EscalationCouncil.EscalationMissing.selector);
        escalations.approve(bytes32("missing"));
    }

    function test_expiredApproveSettles() public {
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.warp(block.timestamp + 1 days);
        vm.prank(councilA);
        escalations.approve(id);
        assertEq(
            uint8(escalations.getEscalation(id).status), uint8(EscalationCouncil.Status.EXPIRED)
        );
    }

    function test_escalationCancelAndInvalidation() public {
        (, bytes32 first) = _pay(agent, 150 * USDC);
        vm.prank(stranger);
        vm.expectRevert(EscalationCouncil.NotWallet.selector);
        escalations.cancel(first);
        vm.prank(owner);
        wallet.cancelEscalation(first);
        assertEq(
            uint8(escalations.getEscalation(first).status),
            uint8(EscalationCouncil.Status.CANCELLED)
        );

        (, bytes32 second) = _pay(agent, 150 * USDC);
        address[] memory council = new address[](2);
        council[0] = councilA;
        council[1] = address(0x3009);
        vm.prank(owner);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (council, 2, 1 days))
        );
        vm.prank(councilA);
        escalations.reject(second);
        assertEq(
            uint8(escalations.getEscalation(second).status),
            uint8(EscalationCouncil.Status.INVALIDATED)
        );
        assertTrue(escalations.isMember(address(wallet), address(0x3009)));
        (address[] memory members, uint8 threshold,) = escalations.councilOf(address(wallet));
        assertEq(members.length, 2);
        assertEq(threshold, 2);
    }

    function test_escalationConfigErrors() public {
        address[] memory dup = new address[](2);
        dup[0] = councilA;
        dup[1] = councilA;
        vm.expectRevert(EscalationCouncil.InvalidCouncil.selector);
        escalations.configureWallet(dup, 1, 1 days);
        address[] memory one = new address[](1);
        one[0] = councilA;
        vm.expectRevert(EscalationCouncil.InvalidThreshold.selector);
        escalations.configureWallet(one, 2, 1 days);
        vm.expectRevert(EscalationCouncil.InvalidExpiry.selector);
        escalations.configureWallet(one, 1, 31 days);
        vm.expectRevert(_denied(Reason.ESCALATION_THRESHOLD));
        escalations.hold(agent, address(usdc), vendor, 1, 0);
    }

    // ---------------------------------------------------------------- reject is a vote

    address internal councilC = address(0x3003);

    /// Council [A, B, C] with `threshold` approvals; the config is immediate while the owner delay
    /// is off.
    function _council3(uint8 threshold) internal {
        address[] memory members = new address[](3);
        members[0] = councilA;
        members[1] = councilB;
        members[2] = councilC;
        vm.prank(owner);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (members, threshold, 1 days))
        );
    }

    function _status(bytes32 id) internal view returns (EscalationCouncil.Status) {
        return escalations.getEscalation(id).status;
    }

    function test_oneRejectOfThree_leavesTheHoldOpen_andTwoApprovalsStillPay() public {
        _council3(2);
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilC);
        escalations.reject(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.PENDING));
        assertEq(escalations.getEscalation(id).rejections, 1);

        vm.prank(councilA);
        escalations.approve(id);
        vm.prank(councilB);
        escalations.approve(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.EXECUTED));
        assertEq(usdc.balanceOf(vendor), 150 * USDC);
    }

    function test_blockingMinority_closesTheHold_andApproveThenReverts() public {
        _council3(2); // approval cannot reach 2 once 2 of 3 reject
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilA);
        escalations.reject(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.PENDING));
        vm.expectEmit(address(escalations));
        emit EscalationCouncil.EscalationSettled(id, EscalationCouncil.Status.REJECTED, Reason.NONE);
        vm.prank(councilB);
        escalations.reject(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.REJECTED));

        vm.prank(councilC);
        vm.expectRevert(EscalationCouncil.EscalationNotPending.selector);
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 0);
    }

    function test_oneVotePerMemberPerHold_approveAndRejectShareIt() public {
        _council3(2);
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.startPrank(councilA);
        escalations.reject(id);
        vm.expectRevert(EscalationCouncil.AlreadySigned.selector);
        escalations.reject(id);
        vm.expectRevert(EscalationCouncil.AlreadySigned.selector);
        escalations.approve(id); // a rejecter cannot also approve
        vm.stopPrank();

        vm.startPrank(councilB);
        escalations.approve(id);
        vm.expectRevert(EscalationCouncil.AlreadySigned.selector);
        escalations.reject(id); // an approver cannot also reject
        vm.expectRevert(EscalationCouncil.AlreadySigned.selector);
        escalations.approve(id);
        vm.stopPrank();
        assertEq(escalations.getEscalation(id).rejections, 1);
        assertEq(escalations.getEscalation(id).approvals, 1);
    }

    function test_councilChangeMidHold_invalidatesAndCountsNoVote() public {
        _council3(2);
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilC);
        escalations.reject(id);

        // The council is replaced while the hold is open: the hold belongs to the old one.
        address[] memory two = new address[](2);
        two[0] = councilA;
        two[1] = councilB;
        vm.prank(owner);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (two, 1, 1 days))
        );
        vm.prank(councilA);
        escalations.reject(id); // settles INVALIDATED and records no vote
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.INVALIDATED));
        assertEq(escalations.getEscalation(id).rejections, 1);
        assertFalse(escalations.rejectedBy(id, councilA));
    }

    function test_theHoldKeepsTheSizeOfTheCouncilItOpenedUnder() public {
        _council3(2);
        (, bytes32 id) = _pay(agent, 150 * USDC);
        assertEq(escalations.getEscalation(id).size, 3);
        _council3(3); // new version; the old hold is invalidated, a new hold sees the new size
        (, bytes32 id2) = _pay(agent, 150 * USDC);
        assertEq(escalations.getEscalation(id2).size, 3);
        assertEq(escalations.getEscalation(id2).threshold, 3);
    }

    function test_whenThresholdEqualsMembers_anySingleMemberVetoes() public {
        _council3(3); // 3 of 3: rejections needed = 3 - 3 + 1 = 1
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilB);
        escalations.reject(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.REJECTED));
    }

    function test_twoOfTwo_oneRejectCloses() public {
        (, bytes32 id) = _pay(agent, 150 * USDC); // the base council is 2 of 2
        vm.prank(councilB);
        escalations.reject(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.REJECTED));
    }

    /// A pending hold reserves no limit budget: the spend is counted only when it is released, so
    /// a hold with a reject sitting open until it expires costs the wallet nothing.
    function test_aStalledHoldReservesNoBudget() public {
        _council3(2);
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilC);
        escalations.reject(id);
        (uint256 day,) = wallet.walletSpent(address(usdc));
        assertEq(day, 0);
        vm.warp(block.timestamp + 1 days);
        escalations.sweepExpired(id);
        assertEq(uint8(_status(id)), uint8(EscalationCouncil.Status.EXPIRED));
    }

    // ---------------------------------------------------------------- guardians

    function test_guardianVoteErrors() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.stopPrank();
        vm.prank(guardianA);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardianModule.voteRecovery(address(wallet), owner);
        vm.prank(guardianA);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardianModule.voteRecovery(address(wallet), guardianB);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianA);
        vm.expectRevert(GuardianModule.AlreadyVoted.selector);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianC);
        vm.expectRevert(GuardianModule.RecoveryPending.selector);
        guardianModule.voteRecovery(address(wallet), address(0x8888));
        vm.prank(stranger);
        vm.expectRevert(GuardianModule.NotAuthorized.selector);
        guardianModule.cancelRecovery(address(wallet));
        vm.expectRevert(GuardianModule.NoRecovery.selector);
        guardianModule.cancelRecovery(address(0x1234));
        (address[] memory list, uint256 threshold, uint256 delay) =
            guardianModule.guardiansOf(address(wallet));
        assertEq(list.length, 3);
        assertEq(threshold, 2);
        assertEq(delay, 2 days);
        vm.prank(stranger);
        vm.expectRevert(GuardianModule.NotGuardian.selector);
        guardianModule.veto(address(wallet), bytes32(0));
    }

    function test_newRecoveryAfterGuardianChangeStartsFresh() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.stopPrank();
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.stopPrank();
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), address(0x8888));
        (address candidate, uint64 eta,,,,) = guardianModule.recoveries(address(wallet));
        assertEq(candidate, address(0), "stale recovery cleared");
        assertEq(eta, 0);
    }

    function test_guardianConfigErrors() public {
        address[] memory withOwner = new address[](2);
        withOwner[0] = guardianA;
        withOwner[1] = owner;
        vm.startPrank(owner);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        _configureGuardians(withOwner, 2, 2 days);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        _configureGuardians(new address[](0), 1, 0);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- factory and adapter

    function test_factoryPredictsAndRejects() public {
        address predicted = factory.predictWallet(address(this), owner, bytes32("p"));
        assertEq(factory.createWallet(owner, bytes32("p")), predicted);
        vm.expectRevert(ArcanumFactory.NotContract.selector);
        factory.createWallet(owner, bytes32("p"));
        vm.expectRevert(ArcanumFactory.ZeroAddress.selector);
        factory.createWallet(address(0), bytes32("q"));
        assertEq(
            factory.walletCodeHash(),
            keccak256(
                abi.encodePacked(
                    SSTORE2.read(factory.walletCode()), SSTORE2.read(factory.walletCodeTail())
                )
            )
        );
    }

    function test_factoryDefaultsOnlyTimelock() public {
        ArcanumFactory.Defaults memory d;
        vm.prank(stranger);
        vm.expectRevert();
        factory.setDefaults(d);
        vm.prank(timelock);
        vm.expectRevert(ArcanumFactory.ZeroAddress.selector);
        factory.setDefaults(d);
    }

    function test_adapterRejectsBadParams() public {
        vm.expectRevert(TransferAuthorizationAdapter.InvalidParams.selector);
        adapter.build(
            address(wallet), abi.encode(false, address(0x1234), vendor, 1, 0, 2, bytes32(0))
        );
        vm.expectRevert(TransferAuthorizationAdapter.InvalidParams.selector);
        adapter.build(
            address(wallet), abi.encode(false, address(usdc), address(wallet), 1, 0, 2, bytes32(0))
        );
        vm.expectRevert(TransferAuthorizationAdapter.InvalidParams.selector);
        adapter.build(
            address(wallet), abi.encode(false, address(usdc), vendor, 1, 5, 5, bytes32(0))
        );
        ISignatureAdapter.Authorization memory receiveAuth = adapter.build(
            address(wallet), abi.encode(true, address(usdc), vendor, 1, 0, 2, bytes32(0))
        );
        ISignatureAdapter.Authorization memory transferAuth = adapter.build(
            address(wallet), abi.encode(false, address(usdc), vendor, 1, 0, 2, bytes32(0))
        );
        assertTrue(receiveAuth.hash != transferAuth.hash);
    }

    // ---------------------------------------------------------------- fee controller

    function test_feeControllerErrors() public {
        vm.startPrank(timelock);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setRecipient(address(0));
        fees.setRecipient(address(0x7EA6));
        fees.setFeeManager(address(0xFEF));
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(5, 5);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
        vm.stopPrank();
        assertEq(fees.recipient(), address(0x7EA6));
        vm.prank(address(0xFEF));
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setWalletRate(address(wallet), true, 31);
    }

    function test_feeTiersDropWithVolume() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](2);
        tiers[0] = FeeController.Tier(0, 10);
        tiers[1] = FeeController.Tier(200 * USDC, 2);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
        (uint256 feeLow,) = fees.quote(address(wallet), address(usdc), 100 * USDC);
        assertEq(feeLow, 100_000);
        _pay(agent, 100 * USDC);
        _pay(agent, 100 * USDC);
        assertEq(fees.volumeOf(address(wallet), address(usdc)), 200 * USDC);
        (uint256 feeHigh,) = fees.quote(address(wallet), address(usdc), 100 * USDC);
        assertEq(feeHigh, 20_000);
        (, uint256 maxPerPayment, FeeController.Tier[] memory stored) = fees.tokenFee(address(usdc));
        assertEq(maxPerPayment, 0);
        assertEq(stored.length, 2);
    }
}
