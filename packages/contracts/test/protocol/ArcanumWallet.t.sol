// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import {
    AgentConfig,
    AgentLimits,
    Payment,
    Reason,
    TokenConfig,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase, FeeOnTransferToken, StaticHook } from "./ArcanumBase.sol";

contract ArcanumWalletTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    // ---------------------------------------------------------------- payments and limits

    function test_pay_allowedMovesFundsAndCounts() public {
        (Verdict verdict,) = _pay(agent, 80 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.ALLOW));
        assertEq(usdc.balanceOf(vendor), 80 * USDC);
        (uint256 day, uint256 month) = wallet.agentSpent(agent, address(usdc));
        assertEq(day, 80 * USDC);
        assertEq(month, 80 * USDC);
    }

    function test_pay_overAgentPerTxIsDenied() public {
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.PER_TX_CAP)
        );
        _pay(agent, 301 * USDC);
    }

    function test_pay_rollingDayCountsAcrossMidnight() public {
        for (uint256 i = 0; i < 6; ++i) {
            _pay(agent, 100 * USDC);
        }
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.AGENT_DAILY_CAP)
        );
        _pay(agent, 1 * USDC);

        vm.warp(block.timestamp + 23 hours);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.AGENT_DAILY_CAP)
        );
        _pay(agent, 1 * USDC);

        vm.warp(block.timestamp + 2 hours);
        _pay(agent, 100 * USDC);
    }

    function test_walletCapIsSharedByAgents() public {
        vm.startPrank(owner);
        _addAgent(agentTwo);
        vm.stopPrank();
        for (uint256 i = 0; i < 6; ++i) {
            _pay(agent, 100 * USDC);
        }
        for (uint256 i = 0; i < 4; ++i) {
            _pay(agentTwo, 100 * USDC);
        }
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.WALLET_DAILY_CAP)
        );
        _pay(agentTwo, 1 * USDC);
    }

    function test_expiredAgentCannotPay() public {
        vm.prank(owner);
        wallet.setAgent(
            agent,
            AgentConfig({
                active: true,
                validAfter: 0,
                validUntil: uint40(block.timestamp + 1 hours),
                categories: type(uint256).max,
                allowlistOnly: false
            })
        );
        _pay(agent, 10 * USDC);
        vm.warp(block.timestamp + 1 hours + 1);
        vm.expectRevert(ArcanumWallet.NotAgent.selector);
        _pay(agent, 10 * USDC);
    }

    function test_removedAgentAndStrangerCannotPay() public {
        vm.prank(owner);
        wallet.removeAgent(agent);
        vm.expectRevert(ArcanumWallet.NotAgent.selector);
        _pay(agent, 10 * USDC);
        vm.expectRevert(ArcanumWallet.NotAgent.selector);
        _pay(stranger, 10 * USDC);
    }

    function test_blockedVendorDeniesOrFreezes() public {
        vm.prank(owner);
        wallet.blockVendor(vendor);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.BLOCKED_VENDOR)
        );
        _pay(agent, 10 * USDC);

        vm.prank(owner);
        wallet.setFlags(false, true);
        (Verdict verdict,) = _pay(agent, 10 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.FREEZE));
        assertTrue(wallet.frozen());
    }

    function test_allowlistAndCategories() public {
        vm.prank(owner);
        wallet.setFlags(true, false);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.ALLOWLIST_REQUIRED)
        );
        _pay(agent, 10 * USDC);

        vm.startPrank(owner);
        _addVendor(vendor, 2, 50 * USDC);
        wallet.setAgent(
            agent,
            AgentConfig({
                active: true,
                validAfter: 0,
                validUntil: 0,
                categories: 1, // API only
                allowlistOnly: false
            })
        );
        vm.stopPrank();
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.CATEGORY_DISABLED)
        );
        _pay(agent, 10 * USDC);

        vm.prank(owner);
        wallet.setAgent(
            agent,
            AgentConfig({
                active: true, validAfter: 0, validUntil: 0, categories: 1 << 2, allowlistOnly: false
            })
        );
        _pay(agent, 50 * USDC);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.PER_VENDOR_CAP)
        );
        _pay(agent, 51 * USDC);
    }

    function test_batchIsAllOrNothing() public {
        Payment[] memory batch = new Payment[](3);
        batch[0] = Payment(address(usdc), vendor, 50 * USDC, bytes32("a"));
        batch[1] = Payment(address(usdc), address(0x4002), 60 * USDC, bytes32("b"));
        batch[2] = Payment(address(usdc), address(0x4003), 150 * USDC, bytes32("c"));
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                ArcanumWallet.BatchItemRejected.selector,
                2,
                Verdict.ESCALATE,
                Reason.ESCALATION_THRESHOLD
            )
        );
        wallet.payBatch(batch);
        assertEq(usdc.balanceOf(vendor), 0);

        batch[2].amount = 70 * USDC;
        vm.prank(agent);
        wallet.payBatch(batch);
        assertEq(usdc.balanceOf(address(0x4003)), 70 * USDC);
        (uint256 day,) = wallet.walletSpent(address(usdc));
        assertEq(day, 180 * USDC);
    }

    function test_senderSurchargeTokenIsRefused() public {
        FeeOnTransferToken taxed = new FeeOnTransferToken();
        taxed.mint(address(wallet), 1_000e18);
        vm.startPrank(owner);
        wallet.setToken(
            address(taxed),
            TokenConfig({
                enabled: true, perTx: 100e18, daily: 100e18, monthly: 100e18, escalationAbove: 0
            })
        );
        wallet.setAgentLimits(agent, address(taxed), AgentLimits(100e18, 100e18, 100e18));
        vm.stopPrank();
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.UnsupportedToken.selector);
        wallet.pay(address(taxed), vendor, 10e18, bytes32(0));
    }

    // ---------------------------------------------------------------- escalation

    function test_escalationReleasesAfterCouncilQuorum() public {
        (Verdict verdict, bytes32 id) = _pay(agent, 150 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.ESCALATE));
        assertEq(usdc.balanceOf(vendor), 0);

        vm.prank(councilA);
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 0);
        vm.prank(councilB);
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 150 * USDC);
        (uint256 day,) = wallet.agentSpent(agent, address(usdc));
        assertEq(day, 150 * USDC);
    }

    function test_escalationRejectedByOneMember() public {
        (, bytes32 id) = _pay(agent, 150 * USDC);
        vm.prank(councilA);
        escalations.reject(id);
        vm.prank(councilB);
        vm.expectRevert();
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 0);
    }

    function test_escalatedReleaseStillRespectsLimits() public {
        (, bytes32 id) = _pay(agent, 250 * USDC);
        for (uint256 i = 0; i < 4; ++i) {
            _pay(agent, 100 * USDC);
        }
        vm.prank(councilA);
        escalations.approve(id);
        vm.prank(councilB);
        escalations.approve(id);
        assertEq(usdc.balanceOf(vendor), 400 * USDC, "release denied by the daily cap");
    }

    // ---------------------------------------------------------------- freeze and owner exits

    function test_frozenBlocksAgentsButOwnerCanWithdraw() public {
        vm.prank(owner);
        wallet.freeze("stop");
        vm.expectRevert(ArcanumWallet.Frozen.selector);
        _pay(agent, 10 * USDC);

        vm.prank(owner);
        wallet.withdraw(address(usdc), owner, 1_000 * USDC);
        assertEq(usdc.balanceOf(owner), 1_000 * USDC);
    }

    function test_ownerCallCannotTargetFeeController() public {
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.ownerCall(address(fees), abi.encodeCall(FeeController.record, (address(usdc), 1)));
    }

    // ---------------------------------------------------------------- owner delay

    function test_ownerDelay_weakeningNeedsScheduleAndWait() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.stopPrank();

        AgentConfig memory config = AgentConfig(true, 0, 0, type(uint256).max, false);
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setAgent(agentTwo, config);

        bytes memory data = abi.encodeCall(ArcanumWallet.setAgent, (agentTwo, config));
        vm.prank(owner);
        wallet.schedule(data);
        vm.expectRevert(ArcanumWallet.NotReady.selector);
        wallet.execute(1, data);

        vm.warp(block.timestamp + 1 days);
        wallet.execute(1, data);
        (, bool valid) = wallet.agentConfig(agentTwo);
        assertTrue(valid);
    }

    function test_ownerDelay_tighteningStaysImmediate() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.stopPrank();
        vm.startPrank(owner);
        wallet.removeAgent(agent);
        wallet.setAgentLimits(agentTwo, address(usdc), AgentLimits(0, 0, 0));
        wallet.freeze("now");
        vm.stopPrank();
        assertTrue(wallet.frozen());
    }

    function test_ownerDelay_instantAllowanceThenScheduled() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 100 * USDC);
        wallet.setOwnerDelay(1 days);
        wallet.withdraw(address(usdc), owner, 100 * USDC);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(address(usdc), owner, 1);

        bytes memory data =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), owner, 5_000 * USDC));
        wallet.schedule(data);
        vm.stopPrank();
        vm.warp(block.timestamp + 1 days);
        wallet.execute(1, data);
        assertEq(usdc.balanceOf(owner), 5_100 * USDC);
    }

    function test_guardiansVetoScheduledAction() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(3 days);
        bytes memory data =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), stranger, 9_000 * USDC));
        (bytes32 id,) = wallet.schedule(data);
        vm.stopPrank();

        vm.prank(guardianA);
        guardianModule.veto(address(wallet), id);
        assertGt(wallet.queuedEta(id), 0);
        vm.prank(guardianB);
        guardianModule.veto(address(wallet), id);
        assertEq(wallet.queuedEta(id), 0);

        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, data);
    }

    // ---------------------------------------------------------------- recovery

    function test_recoveryMovesOwnershipAfterDelayAndPausesAgents() public {
        address newOwner = address(0x9999);
        vm.prank(owner);
        _configureGuardians(_guardians(), 2, 2 days);

        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);

        vm.expectRevert(GuardianModule.NotReady.selector);
        guardianModule.executeRecovery(address(wallet));
        vm.warp(block.timestamp + 2 days);
        guardianModule.executeRecovery(address(wallet));

        assertEq(wallet.owner(), newOwner);
        vm.expectRevert(ArcanumWallet.NotAgent.selector);
        _pay(agent, 10 * USDC);
        vm.prank(newOwner);
        wallet.withdraw(address(usdc), newOwner, 10_000 * USDC);
    }

    function test_ownerAloneCannotCancelRecovery() public {
        address newOwner = address(0x9999);
        vm.prank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);

        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.warp(block.timestamp + 2 days);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner);
    }

    function test_ownerAndGuardianCancelRecovery() public {
        address newOwner = address(0x9999);
        vm.prank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);

        vm.prank(owner);
        guardianModule.cancelRecovery(address(wallet));
        vm.prank(guardianC);
        guardianModule.cancelRecovery(address(wallet));
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(GuardianModule.NoRecovery.selector);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), owner);
    }

    function test_guardianRulesEnforced() public {
        address[] memory one = new address[](1);
        one[0] = guardianA;
        vm.startPrank(owner);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        _configureGuardians(one, 1, 2 days);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        _configureGuardians(_guardians(), 1, 2 days);
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        _configureGuardians(_guardians(), 2, 1 days);
        vm.stopPrank();
    }

    function test_singleGuardianCanFreeze() public {
        vm.prank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.prank(guardianC);
        guardianModule.freeze(address(wallet), "suspicious");
        assertTrue(wallet.frozen());
        vm.prank(stranger);
        vm.expectRevert(GuardianModule.NotGuardian.selector);
        guardianModule.freeze(address(wallet), "x");
    }

    // ---------------------------------------------------------------- signing

    function _signParams(uint256 value, bytes32 nonce) internal view returns (bytes memory) {
        return abi.encode(false, address(usdc), vendor, value, 0, block.timestamp + 1 hours, nonce);
    }

    function test_signedAuthorizationIsCountedAndUsable() public {
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
        bytes memory params = _signParams(50 * USDC, bytes32("n1"));
        vm.prank(agent);
        bytes32 hash = wallet.approveSignature(address(adapter), params);
        assertEq(_sigCheck(hash), bytes4(0x1626ba7e));
        (uint256 day,) = wallet.agentSpent(agent, address(usdc));
        assertEq(day, 50 * USDC);

        vm.prank(vendor);
        usdc.transferWithAuthorization(
            address(wallet), vendor, 50 * USDC, 0, block.timestamp + 1 hours, bytes32("n1"), ""
        );
        assertEq(usdc.balanceOf(vendor), 50 * USDC);
    }

    function test_signingCannotBypassCouncilOrLimits() public {
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                ArcanumWallet.PaymentDenied.selector, Reason.ESCALATION_THRESHOLD
            )
        );
        wallet.approveSignature(address(adapter), _signParams(150 * USDC, bytes32("n2")));

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.PER_TX_CAP)
        );
        wallet.approveSignature(address(adapter), _signParams(301 * USDC, bytes32("n3")));
    }

    function test_signatureInvalidWhenFrozenOrAgentRemoved() public {
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
        vm.prank(agent);
        bytes32 hash =
            wallet.approveSignature(address(adapter), _signParams(20 * USDC, bytes32("n4")));
        vm.prank(owner);
        wallet.removeAgent(agent);
        assertEq(_sigCheck(hash), bytes4(0xffffffff));
        assertEq(_sigCheck(bytes32("random")), bytes4(0xffffffff));
    }

    function test_uninstalledAdapterRefused() public {
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.AdapterNotInstalled.selector);
        wallet.approveSignature(address(adapter), _signParams(20 * USDC, bytes32("n5")));
    }

    // ---------------------------------------------------------------- rule hooks

    function test_hooksCanOnlyTighten() public {
        StaticHook hook = new StaticHook();
        vm.prank(owner);
        wallet.addHook(address(hook));

        hook.set(Verdict.DENY, false);
        vm.expectRevert(abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.HOOK));
        _pay(agent, 10 * USDC);

        hook.set(Verdict.ALLOW, true);
        vm.expectRevert(abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.HOOK));
        _pay(agent, 10 * USDC);

        hook.set(Verdict.ALLOW, false);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.PER_TX_CAP)
        );
        _pay(agent, 301 * USDC);

        hook.set(Verdict.DENY, false);
        vm.prank(owner);
        wallet.withdraw(address(usdc), owner, 1 * USDC);
        assertEq(usdc.balanceOf(owner), 1 * USDC);
    }

    // ---------------------------------------------------------------- fees and plans

    function _setFee(uint256 free, uint256 maxPerPayment, uint256 bps) internal {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, bps);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), free, maxPerPayment, tiers);
    }

    function test_feeFreeAllowanceThenRate() public {
        _setFee(100 * USDC, 0, 5);
        _pay(agent, 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 0);
        _pay(agent, 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 50_000, "0.05% of 100 USDC");
        (uint256 day,) = wallet.agentSpent(agent, address(usdc));
        assertEq(day, 200 * USDC + 50_000, "fee counts against limits");
    }

    function test_feeCappedPerPayment() public {
        _setFee(0, 10_000, 30);
        _pay(agent, 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 10_000);
    }

    function test_feeCeilingCannotBeExceeded() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 31);
        vm.prank(timelock);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    function test_feeTiersMustNotRise() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](2);
        tiers[0] = FeeController.Tier(0, 5);
        tiers[1] = FeeController.Tier(50_000 * USDC, 10);
        vm.prank(timelock);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    function test_onlyTimelockSetsFees() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](0);
        vm.prank(stranger);
        vm.expectRevert();
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    function test_feeManagerCanOnlyLower() public {
        _setFee(0, 0, 5);
        vm.prank(feeManager);
        fees.setWalletRate(address(wallet), true, 30);
        _pay(agent, 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 50_000, "a higher wallet rate never applies");

        vm.prank(feeManager);
        fees.setWalletRate(address(wallet), true, 0);
        _pay(agent, 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 50_000);

        vm.prank(stranger);
        vm.expectRevert(FeeController.NotFeeManager.selector);
        fees.setWalletRate(address(wallet), true, 0);
    }
}
