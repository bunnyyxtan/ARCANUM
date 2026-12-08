// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import {
    InvalidExpiry,
    OracleOptOut,
    ScoreStale,
    SignatureExpired,
    SignatureInvalid,
    ThresholdNotMet,
    ZeroAddress
} from "../../src/libraries/Errors.sol";
import { Events } from "../../src/libraries/Events.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FreezeSource, Reason } from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice The anomaly oracle contract: signed scores, signer and age settings, two-step
///         ownership, and the freeze it triggers on a wallet that opted in.
contract AnomalyOracleTest is ArcanumBase {
    uint256 private constant MAX_SCORE_AGE = 1 days;

    function setUp() public {
        setUpProtocol();
    }

    function test_submitScoreVerifiesOracleSignatureAndRecordsTimestamp() public {
        uint256 deadline = block.timestamp + 5 minutes;
        oracle.submitScore(address(wallet), 740, deadline, _signature(740, deadline));

        assertEq(oracle.latestSigmaBps(address(wallet)), 740);
        assertEq(oracle.latestScoreAt(address(wallet)), block.timestamp);
        assertEq(oracle.scoreNonce(address(wallet)), 1);
    }

    function test_constructorSetsOwnerAndRejectsZeroSignerOrMaxScoreAge() public {
        assertEq(oracle.owner(), timelock);

        vm.expectRevert(ZeroAddress.selector);
        new AnomalyOracle(timelock, address(0), MAX_SCORE_AGE);

        vm.expectRevert(InvalidExpiry.selector);
        new AnomalyOracle(timelock, vm.addr(oracleKey), 0);
    }

    function test_setSignerIsOnlyOwnerAndEmitsRotation() public {
        address nextSigner = vm.addr(0xB0B);

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        oracle.setSigner(nextSigner);

        vm.expectEmit(true, true, false, true, address(oracle));
        emit Events.OracleSignerRotated(vm.addr(oracleKey), nextSigner);
        vm.prank(timelock);
        oracle.setSigner(nextSigner);
        assertEq(oracle.oracleSigner(), nextSigner);
    }

    function test_setSignerRejectsZeroAddress() public {
        vm.expectRevert(ZeroAddress.selector);
        vm.prank(timelock);
        oracle.setSigner(address(0));
    }

    function test_signerRotationRejectsOldSignerAndAcceptsNewSigner() public {
        uint256 nextPrivateKey = 0xB0B;
        vm.prank(timelock);
        oracle.setSigner(vm.addr(nextPrivateKey));
        uint256 deadline = block.timestamp + 5 minutes;
        bytes memory oldSignature = _signature(740, deadline);

        vm.expectRevert(SignatureInvalid.selector);
        oracle.submitScore(address(wallet), 740, deadline, oldSignature);

        oracle.submitScore(
            address(wallet), 740, deadline, _signatureWithKey(740, deadline, nextPrivateKey)
        );
        assertEq(oracle.latestSigmaBps(address(wallet)), 740);
    }

    function test_setMaxScoreAgeIsOnlyOwnerAndEmitsUpdate() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        vm.prank(owner);
        oracle.setMaxScoreAge(2 days);

        vm.expectEmit(false, false, false, true, address(oracle));
        emit Events.MaxScoreAgeUpdated(2 days);
        vm.prank(timelock);
        oracle.setMaxScoreAge(2 days);
        assertEq(oracle.maxScoreAge(), 2 days);
    }

    function test_setMaxScoreAgeRejectsZero() public {
        vm.expectRevert(InvalidExpiry.selector);
        vm.prank(timelock);
        oracle.setMaxScoreAge(0);
    }

    function test_twoStepOwnershipRequiresAcceptanceBeforePendingOwnerCanAct() public {
        address nextOwner = address(0xB0B);
        vm.prank(timelock);
        oracle.transferOwnership(nextOwner);

        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, nextOwner)
        );
        vm.prank(nextOwner);
        oracle.setMaxScoreAge(2 days);

        vm.prank(nextOwner);
        oracle.acceptOwnership();
        vm.prank(nextOwner);
        oracle.setMaxScoreAge(2 days);

        assertEq(oracle.owner(), nextOwner);
        assertEq(oracle.maxScoreAge(), 2 days);
    }

    function test_submitScoreRejectsZeroWallet() public {
        vm.expectRevert(ZeroAddress.selector);
        oracle.submitScore(address(0), 740, block.timestamp, bytes(""));
    }

    function test_submitScoreRejectsInvalidSignature() public {
        uint256 deadline = block.timestamp + 5 minutes;
        bytes memory signature = _signature(740, deadline);

        vm.expectRevert(SignatureInvalid.selector);
        oracle.submitScore(address(wallet), 741, deadline, signature);
    }

    function test_submitScoreRejectsExpiredDeadline() public {
        uint256 deadline = block.timestamp + 5 minutes;
        bytes memory signature = _signature(740, deadline);
        vm.warp(deadline + 1);

        vm.expectRevert(SignatureExpired.selector);
        oracle.submitScore(address(wallet), 740, deadline, signature);
    }

    function test_submitScoreRejectsReplayedSignature() public {
        uint256 deadline = block.timestamp + 5 minutes;
        bytes memory signature = _signature(740, deadline);
        oracle.submitScore(address(wallet), 740, deadline, signature);

        vm.expectRevert(SignatureInvalid.selector);
        oracle.submitScore(address(wallet), 740, deadline, signature);
    }

    function test_triggerFreezeWithinScoreAgeEmitsOracleSource() public {
        _submitScore(740);
        vm.warp(block.timestamp + MAX_SCORE_AGE);

        vm.expectEmit(false, false, false, true, address(wallet));
        emit ArcanumWallet.WalletFrozen(
            FreezeSource.ORACLE, Reason.NONE, address(oracle), bytes("7.4 sigma")
        );
        oracle.triggerFreeze(address(wallet), bytes("7.4 sigma"));
        assertTrue(wallet.frozen());
    }

    function test_triggerFreezeRejectsStaleScore() public {
        _submitScore(740);
        vm.warp(block.timestamp + MAX_SCORE_AGE + 1);

        vm.expectRevert(ScoreStale.selector);
        oracle.triggerFreeze(address(wallet), bytes("stale"));
        assertFalse(wallet.frozen());
    }

    function test_triggerFreezeConsumesScoreAfterUnfreeze() public {
        _submitScore(740);
        oracle.triggerFreeze(address(wallet), bytes("7.4 sigma"));
        vm.prank(owner);
        wallet.unfreeze();

        vm.expectRevert(ThresholdNotMet.selector);
        oracle.triggerFreeze(address(wallet), bytes("stale score"));
        assertFalse(wallet.frozen());
    }

    function test_triggerFreezeRejectsZeroWallet() public {
        vm.expectRevert(ZeroAddress.selector);
        oracle.triggerFreeze(address(0), bytes("zero"));
    }

    function test_triggerFreezeRevertsBelowThreshold() public {
        _submitScore(400);

        vm.expectRevert(ThresholdNotMet.selector);
        oracle.triggerFreeze(address(wallet), bytes("4.0 sigma"));
    }

    function test_walletCanOptOutByRotatingModuleToZero() public {
        _submitScore(740);
        bytes32 oracleModule = wallet.ANOMALY_ORACLE();
        vm.prank(owner);
        wallet.rotateModule(oracleModule, address(0));

        vm.expectRevert(OracleOptOut.selector);
        oracle.triggerFreeze(address(wallet), bytes("opted out"));
    }

    function _submitScore(uint256 sigmaBps) private {
        uint256 deadline = block.timestamp + 5 minutes;
        oracle.submitScore(address(wallet), sigmaBps, deadline, _signature(sigmaBps, deadline));
    }

    function _signature(uint256 sigmaBps, uint256 deadline) private view returns (bytes memory) {
        return _signatureWithKey(sigmaBps, deadline, oracleKey);
    }

    function _signatureWithKey(uint256 sigmaBps, uint256 deadline, uint256 privateKey)
        private
        view
        returns (bytes memory)
    {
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
        bytes32 signedDigest = MessageHashUtils.toEthSignedMessageHash(digest);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, signedDigest);
        return abi.encodePacked(r, s, v);
    }
}
