// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { IArcanumWallet, IGuardianModule } from "./interfaces/IArcanumProtocol.sol";

/// @dev Which guardian module a wallet currently uses (the wallet's own public getter).
interface IWalletModuleView {
    function guardianModule() external view returns (address);
}

/// @notice Guardians for every Arcanum wallet, each wallet in its own namespace. No owner.
/// @dev A wallet configures its own guardians (`msg.sender` is the wallet). Guardians can:
///      freeze the wallet alone; veto a scheduled owner action at the threshold; and, at the
///      threshold, schedule a recovery that hands ownership to a candidate after the recovery
///      delay. Cancelling a scheduled recovery needs the owner and one guardian, so a thief with
///      only the owner key can't block it.
///
///      Trust assumption: guardians reaching the threshold can take the wallet after the delay
///      if the owner and every other guardian stay silent. At least 2 guardians and a threshold
///      of at least 2 are enforced.
contract GuardianModule is IGuardianModule {
    uint256 public constant MIN_GUARDIANS = 2;
    uint256 public constant MAX_GUARDIANS = 8;
    uint256 public constant MIN_RECOVERY_DELAY = 2 days;
    /// @dev 29 days = the longest owner delay (30 days) minus the coupling margin, so an owner
    ///      delay is always possible next to any allowed recovery delay.
    uint256 public constant MAX_RECOVERY_DELAY = 29 days;
    /// @dev How much longer than the recovery delay a wallet's owner delay must be.
    uint256 public constant COUPLING_MARGIN = 1 days;

    error InvalidConfig();
    error NotGuardian();
    error NotAuthorized();
    error AlreadyVoted();
    error NoRecovery();
    error RecoveryPending();
    error NotReady();

    event GuardiansConfigured(
        address indexed wallet, uint256 epoch, address[] guardians, uint256 threshold, uint256 delay
    );
    event QueueCancelVoted(address indexed wallet, address indexed guardian, uint256 votes);
    event GuardianFroze(address indexed wallet, address indexed guardian);
    event VetoVoted(
        address indexed wallet, bytes32 indexed id, address indexed guardian, uint256 votes
    );
    event RecoveryVoted(
        address indexed wallet, address indexed guardian, address indexed candidate, uint256 votes
    );
    event RecoveryScheduled(address indexed wallet, address indexed candidate, uint256 eta);
    event RecoveryCancelled(address indexed wallet);
    event RecoveryExecuted(address indexed wallet, address indexed newOwner);

    struct Config {
        uint64 epoch;
        uint64 threshold;
        uint64 recoveryDelay;
        address[] guardians;
    }

    /// @dev A recovery belongs to the guardian set (epoch) that scheduled it. Replacing the
    ///      guardians retires it, so a set the owner removed can't still take the wallet.
    struct Recovery {
        address candidate;
        uint64 eta;
        uint64 round;
        uint64 epoch;
        bool cancelledByOwner;
        bool cancelledByGuardian;
    }

    mapping(address wallet => Config) private _configs;
    mapping(address wallet => mapping(uint256 epoch => mapping(address => bool))) private _member;
    mapping(address wallet => Recovery) public recoveries;
    mapping(bytes32 key => uint256) private _votes;
    mapping(bytes32 key => bool) private _voted;

    // ---------------------------------------------------------------- configuration

    /// @inheritdoc IGuardianModule
    function configure(address[] calldata guardians_, uint256 threshold, uint256 delay) external {
        address wallet = msg.sender;
        if (guardians_.length != 0) {
            if (
                guardians_.length < MIN_GUARDIANS || guardians_.length > MAX_GUARDIANS
                    || threshold < MIN_GUARDIANS || threshold > guardians_.length
                    || delay < MIN_RECOVERY_DELAY || delay > MAX_RECOVERY_DELAY
            ) revert InvalidConfig();
            // The wallet's owner delay must stay a day longer than this recovery delay.
            uint256 ownerDelay = IArcanumWallet(wallet).ownerDelay();
            if (ownerDelay != 0 && ownerDelay < delay + COUPLING_MARGIN) revert InvalidConfig();
        } else if (threshold != 0 || delay != 0) {
            revert InvalidConfig();
        }

        Config storage config = _configs[wallet];
        uint256 epoch = ++config.epoch;
        address walletOwner = IArcanumWallet(wallet).owner();
        for (uint256 i = 0; i < guardians_.length; ++i) {
            address guardian = guardians_[i];
            if (
                guardian == address(0) || guardian == walletOwner || guardian == wallet
                    || _member[wallet][epoch][guardian]
            ) revert InvalidConfig();
            _member[wallet][epoch][guardian] = true;
        }
        config.guardians = guardians_;
        config.threshold = uint64(threshold);
        config.recoveryDelay = uint64(delay);
        emit GuardiansConfigured(wallet, epoch, guardians_, threshold, delay);
    }

    // ---------------------------------------------------------------- guardian actions

    /// @notice Any single guardian freezes the wallet.
    function freeze(address wallet, bytes calldata reason) external {
        _requireGuardian(wallet);
        emit GuardianFroze(wallet, msg.sender);
        IArcanumWallet(wallet).freeze(reason);
    }

    /// @notice Votes to cancel a scheduled owner action; at the threshold it is cancelled.
    function veto(address wallet, bytes32 id) external {
        _requireGuardian(wallet);
        Config storage config = _configs[wallet];
        bytes32 key = keccak256(abi.encode("veto", wallet, config.epoch, id));
        uint256 votes = _vote(key);
        emit VetoVoted(wallet, id, msg.sender, votes);
        if (votes >= config.threshold) {
            IArcanumWallet(wallet).vetoAction(id);
        }
    }

    /// @notice Votes to cancel every queued owner action. At the threshold the wallet's queue
    ///         epoch moves on and nothing queued before can run. The vote is keyed by that epoch,
    ///         so it works again after each cancel-all. It blocks nothing: the owner can queue again.
    function cancelQueued(address wallet) external {
        _requireGuardian(wallet);
        Config storage config = _configs[wallet];
        bytes32 key = keccak256(
            abi.encode("cancelAll", wallet, config.epoch, IArcanumWallet(wallet).queueEpoch())
        );
        uint256 votes = _vote(key);
        emit QueueCancelVoted(wallet, msg.sender, votes);
        if (votes >= config.threshold) IArcanumWallet(wallet).cancelQueued();
    }

    /// @notice Votes to move ownership to `candidate`. At the threshold a recovery is scheduled
    ///         for the recovery delay from now.
    function voteRecovery(address wallet, address candidate) external {
        _requireGuardian(wallet);
        Config storage config = _configs[wallet];
        if (
            candidate == address(0) || candidate == wallet
                || candidate == IArcanumWallet(wallet).owner()
                || _member[wallet][config.epoch][candidate]
        ) revert InvalidConfig();
        Recovery storage recovery = recoveries[wallet];
        if (recovery.eta != 0) {
            if (recovery.epoch == config.epoch) revert RecoveryPending();
            _endRecovery(recovery);
        }

        bytes32 key =
            keccak256(abi.encode("recovery", wallet, config.epoch, recovery.round, candidate));
        uint256 votes = _vote(key);
        emit RecoveryVoted(wallet, msg.sender, candidate, votes);
        if (votes >= config.threshold) {
            recovery.candidate = candidate;
            recovery.eta = uint64(block.timestamp + config.recoveryDelay);
            recovery.epoch = config.epoch;
            recovery.cancelledByOwner = false;
            recovery.cancelledByGuardian = false;
            emit RecoveryScheduled(wallet, candidate, recovery.eta);
        }
    }

    /// @notice Cancelling a scheduled recovery needs the wallet owner and one guardian.
    function cancelRecovery(address wallet) external {
        Recovery storage recovery = _liveRecovery(wallet);
        if (msg.sender == IArcanumWallet(wallet).owner()) {
            recovery.cancelledByOwner = true;
        } else if (_member[wallet][_configs[wallet].epoch][msg.sender]) {
            recovery.cancelledByGuardian = true;
        } else {
            revert NotAuthorized();
        }
        if (recovery.cancelledByOwner && recovery.cancelledByGuardian) {
            _endRecovery(recovery);
            emit RecoveryCancelled(wallet);
            // Cancelling a recovery also wipes the owner's queue: a thief who cancels late, to
            // slip a queued drain past a re-voted recovery, loses that drain too. A wallet that
            // has rotated away from this module is skipped explicitly. This is deliberately not a
            // try/catch: the caller picks the transaction's gas limit, and a limit tuned to starve
            // the inner call would end the recovery with the queue left alive.
            if (IWalletModuleView(wallet).guardianModule() == address(this)) {
                IArcanumWallet(wallet).cancelQueued();
            }
        }
    }

    /// @notice Completes a matured recovery. Anyone may execute.
    function executeRecovery(address wallet) external {
        Recovery storage recovery = _liveRecovery(wallet);
        if (block.timestamp < recovery.eta) revert NotReady();
        address candidate = recovery.candidate;
        _endRecovery(recovery);
        emit RecoveryExecuted(wallet, candidate);
        IArcanumWallet(wallet).recoverOwnership(candidate);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc IGuardianModule
    function isGuardian(address wallet, address account) public view returns (bool) {
        return _member[wallet][_configs[wallet].epoch][account];
    }

    /// @inheritdoc IGuardianModule
    function maturedRecovery(address wallet) external view returns (bool) {
        Recovery storage recovery = recoveries[wallet];
        return recovery.eta != 0 && recovery.epoch == _configs[wallet].epoch
            && block.timestamp >= recovery.eta;
    }

    /// @inheritdoc IGuardianModule
    function minOwnerDelay(address wallet) external view returns (uint256) {
        Config storage config = _configs[wallet];
        return config.threshold == 0 ? 0 : config.recoveryDelay + COUPLING_MARGIN;
    }

    function guardiansOf(address wallet)
        external
        view
        returns (address[] memory guardians, uint256 threshold, uint256 recoveryDelay)
    {
        Config storage config = _configs[wallet];
        return (config.guardians, config.threshold, config.recoveryDelay);
    }

    function voteCount(bytes32 key) external view returns (uint256) {
        return _votes[key];
    }

    // ---------------------------------------------------------------- internals

    function _liveRecovery(address wallet) private view returns (Recovery storage recovery) {
        recovery = recoveries[wallet];
        if (recovery.eta == 0 || recovery.epoch != _configs[wallet].epoch) revert NoRecovery();
    }

    function _requireGuardian(address wallet) private view {
        if (!isGuardian(wallet, msg.sender)) revert NotGuardian();
    }

    function _vote(bytes32 key) private returns (uint256) {
        bytes32 voteKey = keccak256(abi.encode(key, msg.sender));
        if (_voted[voteKey]) revert AlreadyVoted();
        _voted[voteKey] = true;
        return ++_votes[key];
    }

    function _endRecovery(Recovery storage recovery) private {
        recovery.candidate = address(0);
        recovery.eta = 0;
        recovery.cancelledByOwner = false;
        recovery.cancelledByGuardian = false;
        ++recovery.round;
    }
}
