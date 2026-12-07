// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { Vm } from "forge-std/Vm.sol";
import {
    FreezeSource,
    IPaymentHook,
    Payment,
    PaymentContext,
    Reason,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice Fires the oracle freeze from inside a payment check, then allows the payment.
contract FreezingHook is IPaymentHook {
    AnomalyOracle internal immutable oracle;
    address internal immutable wallet;

    constructor(AnomalyOracle oracle_, address wallet_) {
        oracle = oracle_;
        wallet = wallet_;
    }

    function check(PaymentContext calldata) external returns (Verdict) {
        oracle.triggerFreeze(wallet, "hook");
        return Verdict.ALLOW;
    }
}

/// @notice Runs a matured guardian recovery from inside a payment check, then allows it.
contract RecoveringHook is IPaymentHook {
    GuardianModule internal immutable guardians;
    address internal immutable wallet;

    constructor(GuardianModule guardians_, address wallet_) {
        guardians = guardians_;
        wallet = wallet_;
    }

    function check(PaymentContext calldata) external returns (Verdict) {
        guardians.executeRecovery(wallet);
        return Verdict.ALLOW;
    }
}

/// @notice A freeze or agent retirement that happens while hooks run beats the earlier checks.
contract HookCallbacksTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    function _armFreeze() internal {
        uint256 deadline = block.timestamp + 1 hours;
        oracle.submitScore(address(wallet), 900, deadline, _signScore(900, deadline));
        FreezingHook hook = new FreezingHook(oracle, address(wallet));
        vm.prank(owner);
        wallet.addHook(address(hook));
    }

    function test_oracleFreezeSetOffByAHookStaysOwnerClearableUnderTheDelay() public {
        _armFreeze();
        vm.prank(owner);
        wallet.setOwnerDelay(1 hours);
        vm.prank(agent);
        wallet.pay(address(usdc), vendor, 100 * USDC, bytes32("p"));
        assertTrue(wallet.frozen());
        assertTrue(wallet.oracleFrozen());
        vm.prank(owner);
        wallet.unfreeze();
        assertFalse(wallet.frozen());
    }

    function test_freezeInsideAHookStopsThePayment() public {
        _armFreeze();
        vm.recordLogs();
        vm.prank(agent);
        (Verdict verdict,) = wallet.pay(address(usdc), vendor, 100 * USDC, bytes32("p"));

        // Exactly one freeze event, naming the oracle that actually froze the wallet.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 frozenTopic = keccak256("WalletFrozen(uint8,uint8,address,bytes)");
        uint256 freezes;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(wallet) && logs[i].topics[0] == frozenTopic) {
                ++freezes;
                (FreezeSource source,,,) =
                    abi.decode(logs[i].data, (FreezeSource, Reason, address, bytes));
                assertEq(uint8(source), uint8(FreezeSource.ORACLE));
            }
        }
        assertEq(freezes, 1);

        assertEq(uint8(verdict), uint8(Verdict.FREEZE));
        assertTrue(wallet.frozen());
        assertEq(usdc.balanceOf(vendor), 0);
        (uint256 day, uint256 month) = wallet.walletSpent(address(usdc));
        assertEq(day + month, 0);
    }

    function test_freezeInsideAHookEndsTheBatchUnpaid() public {
        _armFreeze();
        Payment[] memory payments = new Payment[](2);
        payments[0] = Payment(address(usdc), vendor, 10 * USDC, bytes32("a"));
        payments[1] = Payment(address(usdc), vendor, 10 * USDC, bytes32("b"));
        vm.prank(agent);
        wallet.payBatch(payments);

        assertTrue(wallet.frozen());
        assertEq(usdc.balanceOf(vendor), 0);
    }

    function test_freezeInsideAHookStoresNoSignature() public {
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
        _armFreeze();

        bytes32 nonce = bytes32("s");
        uint256 validBefore = block.timestamp + 30 minutes;
        vm.prank(agent);
        bytes32 hash = wallet.approveSignature(
            address(adapter),
            abi.encode(false, address(usdc), vendor, 100 * USDC, 0, validBefore, nonce)
        );
        assertEq(hash, bytes32(0));

        vm.prank(owner);
        wallet.unfreeze();
        vm.expectRevert();
        usdc.transferWithAuthorization(
            address(wallet), vendor, 100 * USDC, 0, validBefore, nonce, ""
        );
        assertEq(usdc.balanceOf(vendor), 0);
    }

    function test_recoveryInsideAHookStopsTheRetiredAgent() public {
        vm.prank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), stranger);
        RecoveringHook hook = new RecoveringHook(guardianModule, address(wallet));
        vm.prank(owner);
        wallet.addHook(address(hook));
        vm.warp(block.timestamp + 2 days);

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, Reason.AGENT_INACTIVE)
        );
        wallet.pay(address(usdc), vendor, 100 * USDC, bytes32("r"));
        assertEq(usdc.balanceOf(vendor), 0);

        // The recovery itself still goes through on its own.
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), stranger);
    }

    function _signScore(uint256 sigmaBps, uint256 deadline) internal view returns (bytes memory) {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(oracle),
                address(wallet),
                sigmaBps,
                oracle.scoreNonce(address(wallet)),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(oracleKey, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }
}
