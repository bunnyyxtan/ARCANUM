// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { VendorRegistry } from "../../src/VendorRegistry.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { ArcanumFactory } from "../../src/protocol/ArcanumFactory.sol";
import { GatewayBurnIntentAdapter } from "../../src/protocol/adapters/GatewayBurnIntentAdapter.sol";
import {
    AgentLimits,
    IEscalationCouncil,
    IGuardianModule,
    IPaymentHook,
    ISignatureAdapter,
    Payment,
    PaymentContext,
    TokenConfig,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase, StaticHook } from "./ArcanumBase.sol";

/// @notice Reports "1 USDC to the vendor" but returns the hash of a different transfer.
contract LyingAdapter is ISignatureAdapter {
    function build(address, bytes calldata params) external view returns (Authorization memory) {
        (address token, address recipient, bytes32 hash) =
            abi.decode(params, (address, address, bytes32));
        return Authorization({
            hash: hash,
            token: token,
            recipient: recipient,
            amount: 1e6,
            expiry: block.timestamp + 30 minutes,
            verifier: token
        });
    }
}

/// @notice Runs a matured owner action from inside a payment check.
contract QueuedActionHook is IPaymentHook {
    ArcanumWallet internal immutable target;
    uint256 internal immutable nonce;
    bytes internal data;

    constructor(ArcanumWallet target_, uint256 nonce_, bytes memory data_) {
        target = target_;
        nonce = nonce_;
        data = data_;
    }

    function check(PaymentContext calldata) external returns (Verdict) {
        target.execute(nonce, data);
        return Verdict.ALLOW;
    }
}

/// @notice Regression tests for the findings of the external reviews. Each test fails on the
///         code the reviews were run against.
contract AuditRegressionsTest is ArcanumBase {
    bytes4 internal constant MAGIC = 0x1626ba7e;
    bytes4 internal constant INVALID = 0xffffffff;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
    }

    function _approve(uint256 value, bytes32 nonce) internal returns (bytes32) {
        vm.prank(agent);
        return wallet.approveSignature(
            address(adapter),
            abi.encode(false, address(usdc), vendor, value, 0, block.timestamp + 30 minutes, nonce)
        );
    }

    function _feeOn() internal {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    // ------------------------------------------------ adapters and modules

    function test_unapprovedAdapterCannotBeInstalled() public {
        LyingAdapter liar = new LyingAdapter();
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.setAdapter(address(liar), true);
    }

    function test_withdrawnAdapterApprovalKillsItsSignaturesAndNewOnes() public {
        bytes32 hash = _approve(10 * USDC, bytes32("n1"));
        assertEq(_sigCheck(hash), MAGIC);
        bytes32 kind = factory.SIGNATURE_ADAPTER();
        vm.prank(timelock);
        factory.setApproved(kind, address(adapter), false);
        assertEq(_sigCheck(hash), INVALID);
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.approveSignature(
            address(adapter),
            abi.encode(
                false,
                address(usdc),
                vendor,
                1 * USDC,
                0,
                block.timestamp + 30 minutes,
                bytes32("n2")
            )
        );
    }

    function test_approvalIsPerRole() public {
        // The vendor registry is approved as a registry, never as a guardian module or adapter.
        bytes32 guardianKey = wallet.GUARDIAN_MODULE();
        vm.startPrank(owner);
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.rotateModule(guardianKey, address(vendors));
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.rotateModule(guardianKey, address(adapter));
        vm.expectRevert(ArcanumWallet.NotApproved.selector);
        wallet.setAdapter(address(guardianModule), true);
        vm.stopPrank();
        assertEq(factory.GUARDIAN_MODULE(), wallet.GUARDIAN_MODULE());
        assertEq(factory.ESCALATION_MANAGER(), wallet.ESCALATION_MANAGER());
        assertEq(factory.VENDOR_REGISTRY(), wallet.VENDOR_REGISTRY());
        assertEq(factory.ANOMALY_ORACLE(), wallet.ANOMALY_ORACLE());
        assertEq(factory.SIGNATURE_ADAPTER(), wallet.SIGNATURE_ADAPTER());
    }

    function test_unapprovedModulesCannotBeRotatedIn() public {
        VendorRegistry fakeRegistry = new VendorRegistry();
        bytes32[3] memory keys =
            [wallet.GUARDIAN_MODULE(), wallet.ESCALATION_MANAGER(), wallet.VENDOR_REGISTRY()];
        vm.startPrank(owner);
        for (uint256 i = 0; i < keys.length; ++i) {
            vm.expectRevert(ArcanumWallet.NotApproved.selector);
            wallet.rotateModule(keys[i], address(fakeRegistry));
        }
        // Opting out of the oracle needs no approval.
        wallet.rotateModule(wallet.ANOMALY_ORACLE(), address(0));
        vm.stopPrank();
    }

    // ------------------------------------------------ signatures and rule changes

    function test_lowerLimitsRetireApprovedSignatures() public {
        bytes32 hash = _approve(100 * USDC, bytes32("a"));
        vm.prank(owner);
        wallet.setToken(
            address(usdc), TokenConfig(true, 200 * USDC, 1_000 * USDC, 5_000 * USDC, 100 * USDC)
        );
        assertEq(_sigCheck(hash), INVALID);

        hash = _approve(50 * USDC, bytes32("b"));
        vm.prank(owner);
        wallet.setAgentLimits(agent, address(usdc), AgentLimits(1 * USDC, 1 * USDC, 1 * USDC));
        assertEq(_sigCheck(hash), INVALID);
    }

    function test_allowlistAndVendorChangesRetireApprovedSignatures() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        vm.prank(owner);
        wallet.setFlags(true, false);
        assertEq(_sigCheck(hash), INVALID);

        vm.prank(owner);
        _addVendor(vendor, 0, 0);
        hash = _approve(10 * USDC, bytes32("b"));
        assertEq(_sigCheck(hash), MAGIC);
        vm.prank(owner);
        wallet.ownerCall(address(vendors), abi.encodeCall(VendorRegistry.removeVendor, (vendor)));
        assertEq(_sigCheck(hash), INVALID);
    }

    /// Indexers learn about retired signatures from this event, not by replaying every rule.
    function test_ruleChangeEmitsSignaturesRetired() public {
        _approve(10 * USDC, bytes32("a"));
        uint256 next = wallet.signatureEpoch() + 1;
        vm.expectEmit(address(wallet));
        emit ArcanumWallet.SignaturesRetired(next);
        vm.prank(owner);
        wallet.setFlags(true, false);
        vm.expectEmit(address(wallet));
        emit ArcanumWallet.SignaturesRetired(next + 1);
        vm.prank(owner);
        wallet.revokeAllSignatures();
    }

    function test_newHookRetiresApprovedSignatures() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        StaticHook hook = new StaticHook();
        vm.prank(owner);
        wallet.addHook(address(hook));
        assertEq(_sigCheck(hash), INVALID);
    }

    // ------------------------------------------------ round two

    /// An approval counts toward fee volume, so signatures can't reuse the free allowance.
    function test_signaturesUseUpTheFreeAllowance() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 10 * USDC, 0, tiers);
        _approve(10 * USDC, bytes32("a"));
        assertEq(fees.volumeOf(address(wallet), address(usdc)), 10 * USDC);
        assertEq(usdc.balanceOf(treasury), 0, "inside the free allowance");
        _approve(10 * USDC, bytes32("b"));
        assertEq(usdc.balanceOf(treasury), 30_000, "0.3% of the second 10 USDC");
    }

    /// Only the token the hash was built for may redeem it, so a contract with the same EIP-712
    /// domain can't reuse it.
    function test_signatureIsBoundToItsToken() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        assertEq(_sigCheck(hash), MAGIC);
        vm.prank(stranger);
        assertEq(wallet.isValidSignature(hash, ""), INVALID);
        vm.prank(address(fees));
        assertEq(wallet.isValidSignature(hash, ""), INVALID);
    }

    function test_reinstallingAnAdapterDoesNotReviveSignatures() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        vm.startPrank(owner);
        wallet.setAdapter(address(adapter), false);
        wallet.setAdapter(address(adapter), true);
        vm.stopPrank();
        assertEq(_sigCheck(hash), INVALID);
    }

    function test_withdrawnApprovalIsPermanent() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        bytes32 kind = factory.SIGNATURE_ADAPTER();
        vm.startPrank(timelock);
        factory.setApproved(kind, address(adapter), false);
        vm.expectRevert(ArcanumFactory.ApprovalWithdrawn.selector);
        factory.setApproved(kind, address(adapter), true);
        vm.stopPrank();
        assertEq(_sigCheck(hash), INVALID);
        assertTrue(factory.wasWithdrawn(kind, address(adapter)));
    }

    function test_withdrawnDefaultStopsWalletCreation() public {
        bytes32 kind = factory.GUARDIAN_MODULE();
        (,,, IGuardianModule current) = factory.defaults();
        vm.prank(timelock);
        factory.setApproved(kind, address(current), false);
        vm.expectRevert(ArcanumFactory.DefaultWithdrawn.selector);
        factory.createWallet(owner, bytes32("after-withdrawal"));
    }

    // ------------------------------------------------ owner actions inside a payment

    /// @dev Schedules `action`, lets it mature and installs a hook that tries to run it.
    function _queueAndHook(bytes memory action) internal returns (uint256 nonce) {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), USDC);
        wallet.setOwnerDelay(1 hours);
        nonce = wallet.queueNonce() + 1;
        (, uint256 eta) = wallet.schedule(action);
        vm.warp(eta);
        wallet.addHook(address(new QueuedActionHook(wallet, nonce, action)));
        vm.stopPrank();
    }

    function test_hookCannotRunAQueuedActionDuringAPayment() public {
        bytes memory action = abi.encodeCall(wallet.setFlags, (true, false));
        uint256 nonce = _queueAndHook(action);

        vm.prank(agent);
        try wallet.pay(address(usdc), vendor, USDC, bytes32("race")) { } catch { }
        assertEq(usdc.balanceOf(vendor), 0);
        assertFalse(wallet.requireAllowlist());

        wallet.execute(nonce, action);
        assertTrue(wallet.requireAllowlist());
    }

    function test_hookCannotTightenLimitsDuringASignatureApproval() public {
        AgentLimits memory tightened = AgentLimits({ perTx: 1, daily: 1, monthly: 1 });
        _queueAndHook(abi.encodeCall(wallet.setAgentLimits, (agent, address(usdc), tightened)));

        bytes32 nonce = bytes32("reentrant");
        vm.prank(agent);
        try wallet.approveSignature(
            address(adapter),
            abi.encode(
                false, address(usdc), vendor, 100 * USDC, 0, block.timestamp + 30 minutes, nonce
            )
        ) {
            try usdc.transferWithAuthorization(
                address(wallet), vendor, 100 * USDC, 0, block.timestamp + 30 minutes, nonce, ""
            ) { }
                catch { }
        } catch { }
        assertEq(usdc.balanceOf(vendor), 0);
    }

    // ------------------------------------------------ freeze verdicts

    function test_freezeVerdictFreezesInBatchAndSignaturePaths() public {
        StaticHook hook = new StaticHook();
        hook.set(Verdict.FREEZE, false);
        vm.prank(owner);
        wallet.addHook(address(hook));

        Payment[] memory batch = new Payment[](1);
        batch[0] = Payment(address(usdc), vendor, 10 * USDC, bytes32("m"));
        vm.prank(agent);
        wallet.payBatch(batch);
        assertTrue(wallet.frozen());
        assertEq(usdc.balanceOf(vendor), 0);

        vm.prank(owner);
        wallet.unfreeze();
        vm.prank(agent);
        bytes32 hash = wallet.approveSignature(
            address(adapter),
            abi.encode(
                false,
                address(usdc),
                vendor,
                10 * USDC,
                0,
                block.timestamp + 30 minutes,
                bytes32("s")
            )
        );
        assertEq(hash, bytes32(0));
        assertTrue(wallet.frozen());
    }

    // ------------------------------------------------ recovery

    function test_recoveryLetsTheNewOwnerUndoWhatAThiefSetUp() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        wallet.setInstantAllowance(address(usdc), 100 * USDC);
        wallet.setOwnerDelay(3 days);
        // A thief with the key tightens everything as far as it goes, all immediately.
        wallet.setInstantAllowance(address(usdc), 1);
        wallet.setOwnerDelay(30 days);
        StaticHook hook = new StaticHook();
        hook.set(Verdict.DENY, false);
        wallet.addHook(address(hook));
        wallet.freeze("thief");
        vm.stopPrank();

        address newOwner = address(0xBEEF);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.warp(block.timestamp + 2 days + 1);
        guardianModule.executeRecovery(address(wallet));

        assertEq(wallet.owner(), newOwner);
        assertEq(wallet.ownerDelay(), 0);
        uint256 balance = usdc.balanceOf(address(wallet));
        vm.startPrank(newOwner);
        wallet.withdraw(address(usdc), newOwner, balance);
        wallet.removeHook(address(hook));
        wallet.unfreeze();
        vm.stopPrank();
        assertEq(usdc.balanceOf(newOwner), balance);
    }

    // ------------------------------------------------ fees

    function test_feeManagerCanOnlyLowerARate() public {
        vm.startPrank(feeManager);
        fees.setWalletRate(address(wallet), true, 10);
        fees.setWalletRate(address(wallet), true, 0);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setWalletRate(address(wallet), true, 5);
        vm.expectRevert(FeeController.InvalidConfig.selector);
        fees.setWalletRate(address(wallet), false, 0);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", feeManager));
        fees.clearWalletRate(address(wallet));
        vm.stopPrank();
        // Only the timelock removes a cap; the fee manager can then set a new one.
        vm.prank(timelock);
        fees.clearWalletRate(address(wallet));
        (bool set,) = fees.walletRates(address(wallet));
        assertFalse(set);
        vm.prank(feeManager);
        fees.setWalletRate(address(wallet), true, 20);
    }

    function test_walletAsFeeRecipientDoesNotBlockPayments() public {
        _feeOn();
        vm.prank(timelock);
        fees.setRecipient(address(wallet));
        (Verdict verdict,) = _pay(agent, 50 * USDC);
        assertEq(uint8(verdict), uint8(Verdict.ALLOW));
        assertEq(usdc.balanceOf(vendor), 50 * USDC);
    }

    function test_paymentCannotSkipTheFeeByDrainingTheBalance() public {
        _feeOn();
        uint256 extra = usdc.balanceOf(address(wallet)) - 50 * USDC;
        vm.prank(owner);
        wallet.withdraw(address(usdc), owner, extra);
        vm.prank(agent);
        vm.expectRevert();
        wallet.pay(address(usdc), vendor, 50 * USDC, bytes32("m"));
        assertEq(usdc.balanceOf(vendor), 0);
    }

    // ------------------------------------------------ factory

    /// Tests run without the 24,576-byte code size limit, so check the factory's data contracts
    /// here. The wallet's own runtime size is checked by scripts/deploy/build-artifacts.mjs on the
    /// src-only build that gets deployed: test builds compile it about 1.2 KB larger.
    function test_storedWalletCodeFitsTheSizeLimit() public view {
        assertLe(factory.walletCode().code.length, 24_576);
        assertLe(factory.walletCodeTail().code.length, 24_576);
        assertLe(address(factory).code.length, 24_576);
    }

    function test_predictionSurvivesADefaultsChange() public {
        address predicted = factory.predictWallet(address(this), owner, bytes32("later"));
        VendorRegistry nextRegistry = new VendorRegistry();
        vm.prank(timelock);
        factory.setDefaults(
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(escalations)),
                vendorRegistry: nextRegistry,
                anomalyOracle: address(oracle),
                guardianModule: IGuardianModule(address(guardianModule))
            })
        );
        assertEq(factory.createWallet(owner, bytes32("later")), predicted);
    }

    // ------------------------------------------------ Gateway destination

    function test_gatewayIntentMustTargetTheMinterAndListedToken() public {
        uint32[] memory domains = new uint32[](1);
        domains[0] = 6;
        address[] memory tokens = new address[](1);
        tokens[0] = address(0xC1);
        GatewayBurnIntentAdapter gateway = new GatewayBurnIntentAdapter(
            address(escalations), address(0xC0), address(usdc), 26, domains, tokens
        );
        GatewayBurnIntentAdapter.Intent memory intent = GatewayBurnIntentAdapter.Intent({
            maxBlockHeight: block.number + 1_000,
            maxFee: 0,
            destinationDomain: 6,
            destinationContract: bytes32(uint256(0xC0)),
            destinationToken: bytes32(uint256(0xC1)),
            destinationRecipient: bytes32(uint256(uint160(vendor))),
            destinationCaller: bytes32(0),
            value: 10 * USDC,
            salt: bytes32("s"),
            expiry: block.timestamp + 30 minutes
        });
        gateway.build(address(wallet), abi.encode(intent));

        intent.destinationContract = bytes32(uint256(0xDEAD));
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(intent));

        intent.destinationContract = bytes32(uint256(0xC0));
        intent.destinationToken = bytes32(uint256(0xDEAD));
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(intent));

        intent.destinationToken = bytes32(uint256(0xC1));
        intent.destinationDomain = 999;
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(intent));
    }
}
