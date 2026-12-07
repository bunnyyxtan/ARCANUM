// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice PoCs for the two findings the shipped tests miss: the same-block tie at the end of the
///         guardian reaction margin, and the compromised-oracle-signer freeze loop.
contract ArcanumAuditRound2Test is ArcanumBase {
    address internal thief = address(0xBAD1);
    address internal newOwner = address(0xC0FFEE);
    uint256 internal constant RECOVERY = 3 days;
    /// The shortest owner delay the coupling allows next to a 3 day recovery delay.
    uint256 internal constant DELAY = 4 days;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    function _arm() internal {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, RECOVERY);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();
    }

    /// Guardians who react in the last second of the margin get a recovery whose eta EQUALS the
    /// thief's first queued action — same block, ordering decides. If the thief's execute is
    /// sequenced first, the funds are gone before the recovery lands. The design claims a
    /// recovery voted inside the margin always lands first.
    function test_thiefWinsTheSameBlockTieAtTheMarginEnd() public {
        _arm();
        uint256 t0 = block.timestamp;
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), thief, 9_000 * USDC));
        vm.prank(owner); // the thief holds the owner key
        (, uint256 eta) = wallet.schedule(drain);

        // Guardians use the whole margin to react, then vote.
        vm.warp(t0 + 1 days);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);
        (, uint64 recoveryEta,,,,) = guardianModule.recoveries(address(wallet));
        assertEq(uint256(recoveryEta), eta, "setup: the recovery ties the thief's first action");

        // Same block, both matured; the thief's transaction is sequenced first.
        vm.warp(eta);
        (bool ok,) = address(wallet).call(abi.encodeCall(ArcanumWallet.execute, (1, drain)));
        guardianModule.executeRecovery(address(wallet));

        assertFalse(ok, "the thief's queued action executed at the same second as the recovery");
        assertEq(usdc.balanceOf(thief), 0, "thief drained the wallet at the tie");
        assertEq(wallet.owner(), newOwner);
    }

    /// Same tie, but the thief's first queued action drops the guardians: the pending recovery
    /// dies with them and the thief keeps the wallet.
    function test_thiefKillsThePendingRecoveryAtTheTie() public {
        _arm();
        uint256 t0 = block.timestamp;
        bytes memory dropGuardians = abi.encodeCall(
            ArcanumWallet.ownerCall,
            (
                address(guardianModule),
                abi.encodeCall(GuardianModule.configure, (new address[](0), 0, 0))
            )
        );
        vm.prank(owner);
        (, uint256 eta) = wallet.schedule(dropGuardians);

        vm.warp(t0 + 1 days);
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), newOwner);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), newOwner);

        vm.warp(eta);
        (bool ok,) = address(wallet).call(abi.encodeCall(ArcanumWallet.execute, (1, dropGuardians)));
        assertFalse(ok, "the thief dropped the guardians at the same second as the recovery");
        // After the fix the recovery is still alive and takes the wallet.
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner, "recovery dead: thief keeps the wallet");
    }

    /// A compromised oracle signer re-freezes the wallet every time the owner clears the
    /// oracle-only freeze. The owner's only self-serve remedy (opting out of the oracle) is a
    /// weakening change that waits the whole owner delay, so agent payments stay bricked until
    /// the Safe rotates the signer or the queue matures.
    function test_oracleSignerFreezeSpamBricksAgentsUntilDelayedOptOut() public {
        vm.prank(owner);
        wallet.setOwnerDelay(1 hours); // the minimum; the same loop works for 30 days

        _freezeOnce();
        assertTrue(wallet.frozen());
        vm.prank(owner);
        wallet.unfreeze(); // instant, because the freeze was oracle-only
        assertFalse(wallet.frozen());

        // The owner's instant remedy does not exist: opting out is delayed.
        bytes32 oracleKey_ = wallet.ANOMALY_ORACLE();
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.rotateModule(oracleKey_, address(0));

        // The signer tries to freeze again at once, and again after every unfreeze: the oracle's
        // per-wallet cooldown refuses (changed from the audit's expectation that it succeeds).
        uint256 deadline = block.timestamp + 1 hours;
        oracle.submitScore(address(wallet), 900, deadline, _signScore(900, deadline));
        vm.expectRevert(AnomalyOracle.FreezeCooldown.selector);
        oracle.triggerFreeze(address(wallet), "spam");
        assertFalse(wallet.frozen());

        // Agents must be able to pay after the owner cleared the oracle freeze.
        vm.prank(agent);
        (bool ok,) = address(wallet)
            .call(
                abi.encodeCall(ArcanumWallet.pay, (address(usdc), vendor, 10 * USDC, bytes32("m")))
            );
        assertTrue(ok, "agents stay bricked while the signer is hostile");
        assertEq(usdc.balanceOf(vendor), 10 * USDC);
    }

    function _freezeOnce() internal {
        uint256 deadline = block.timestamp + 1 hours;
        oracle.submitScore(address(wallet), 900, deadline, _signScore(900, deadline));
        oracle.triggerFreeze(address(wallet), "spam");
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
