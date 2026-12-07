// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { IAnomalyOracle } from "./interfaces/IAnomalyOracle.sol";
import { IGuardedWallet } from "./interfaces/IGuardedWallet.sol";
import {
    InvalidExpiry,
    OracleOptOut,
    ScoreStale,
    SignatureExpired,
    SignatureInvalid,
    ThresholdNotMet,
    ZeroAddress
} from "./libraries/Errors.sol";
import { Events } from "./libraries/Events.sol";

/// @notice Verifies signed anomaly scores and freezes opted-in wallets above threshold.
/// @dev The signer and the score freshness bound are owner-rotatable so a key compromise
///      or a stalled scorer is handled here, not by redeploying and re-pointing wallets.
contract AnomalyOracle is IAnomalyOracle, Ownable2Step {
    address public oracleSigner;
    uint256 public maxScoreAge;
    mapping(address wallet => uint256 sigmaBps) public latestSigmaBps;
    mapping(address wallet => uint256 timestamp) public latestScoreAt;
    mapping(address wallet => uint256 nonce) public scoreNonce;

    error SignerIsOwner();
    error FreezeCooldown();

    /// @notice After a wallet is frozen by this oracle it cannot be frozen by it again for this
    ///         long. The first freeze is instant; the owner's instant clear then buys real
    ///         service time even if the signer key is hostile and keeps submitting scores. The
    ///         Safe replacing the signer (`setSigner`) is the final remedy.
    uint256 public constant FREEZE_COOLDOWN = 1 hours;
    mapping(address wallet => uint256 timestamp) public lastFreezeAt;

    /// @notice Sets the owner, the initial score signer and the score freshness bound.
    constructor(address owner_, address oracleSigner_, uint256 maxScoreAge_) Ownable(owner_) {
        _setSigner(oracleSigner_);
        _setMaxScoreAge(maxScoreAge_);
    }

    /// @inheritdoc IAnomalyOracle
    function submitScore(
        address wallet,
        uint256 sigmaBps,
        uint256 deadline,
        bytes calldata signature
    ) external {
        if (wallet == address(0)) {
            revert ZeroAddress();
        }
        if (block.timestamp > deadline) {
            revert SignatureExpired();
        }

        uint256 nonce = scoreNonce[wallet];
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(this),
                wallet,
                sigmaBps,
                nonce,
                deadline
            )
        );
        address recovered =
            ECDSA.recover(MessageHashUtils.toEthSignedMessageHash(digest), signature);
        if (recovered != oracleSigner) {
            revert SignatureInvalid();
        }

        scoreNonce[wallet] = nonce + 1;
        latestSigmaBps[wallet] = sigmaBps;
        latestScoreAt[wallet] = block.timestamp;
        emit Events.AnomalyScoreSubmitted(wallet, sigmaBps, block.timestamp);
    }

    /// @inheritdoc IAnomalyOracle
    function triggerFreeze(address wallet, bytes calldata reason) external {
        if (wallet == address(0)) {
            revert ZeroAddress();
        }

        IGuardedWallet guardedWallet = IGuardedWallet(wallet);
        if (address(guardedWallet.anomalyOracle()) != address(this)) {
            revert OracleOptOut();
        }
        if (latestSigmaBps[wallet] <= guardedWallet.anomalyFreezeThresholdBps()) {
            revert ThresholdNotMet();
        }
        if (block.timestamp > latestScoreAt[wallet] + maxScoreAge) {
            revert ScoreStale();
        }

        uint256 lastFreeze = lastFreezeAt[wallet];
        if (lastFreeze != 0 && block.timestamp < lastFreeze + FREEZE_COOLDOWN) {
            revert FreezeCooldown();
        }

        // Consume the score so one signed score cannot re-freeze after an owner unfreeze.
        latestSigmaBps[wallet] = 0;

        bool wasFrozen = guardedWallet.frozen();
        guardedWallet.triggerFreeze(reason);
        // The cooldown starts only when this call really froze the wallet: a trigger on a wallet
        // that a guardian or the owner had already frozen must not start it.
        if (!wasFrozen && guardedWallet.frozen()) {
            lastFreezeAt[wallet] = block.timestamp;
        }
    }

    /// @notice Replaces the address whose score signatures are accepted.
    function setSigner(address newSigner) external onlyOwner {
        _setSigner(newSigner);
    }

    /// @notice Sets how old a submitted score may be and still authorise a freeze.
    function setMaxScoreAge(uint256 maxScoreAge_) external onlyOwner {
        _setMaxScoreAge(maxScoreAge_);
    }

    /// @dev The score signer can never become the owner either, so the owner-only `setSigner`
    ///      stays out of the signer's reach. This also runs at construction (signer still unset).
    function _transferOwnership(address newOwner) internal override {
        if (newOwner != address(0) && newOwner == oracleSigner) {
            revert SignerIsOwner();
        }
        super._transferOwnership(newOwner);
    }

    function _setSigner(address newSigner) private {
        if (newSigner == address(0)) {
            revert ZeroAddress();
        }
        // The score signer is a hot key. It must never also be the key that can replace it.
        if (newSigner == owner()) {
            revert SignerIsOwner();
        }
        address previousSigner = oracleSigner;
        oracleSigner = newSigner;
        emit Events.OracleSignerRotated(previousSigner, newSigner);
    }

    function _setMaxScoreAge(uint256 maxScoreAge_) private {
        if (maxScoreAge_ == 0) {
            revert InvalidExpiry();
        }
        maxScoreAge = maxScoreAge_;
        emit Events.MaxScoreAgeUpdated(maxScoreAge_);
    }
}
