// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { IArcanumWallet, IEscalationCouncil, Reason } from "./interfaces/IArcanumProtocol.sol";

/// @notice Holds agent payments above a wallet's escalation threshold until its council decides.
/// @dev Each wallet configures its own council (`msg.sender` is the wallet). An escalation is
///      bound to the council version it was held under: once the council changes it settles as
///      INVALIDATED instead of being decided by people who never saw it. Expiry also settles on
///      touch. Approving and rejecting are votes, one per member per hold, final. A hold closes as
///      REJECTED once approval can no longer reach the threshold: when rejections reach
///      `members - threshold + 1` of the council it was held under, so when the threshold equals
///      the number of members any single member can still veto. Fewer rejections leave it open for
///      the rest to approve. At the threshold the wallet re-checks every rule except the threshold
///      itself before paying.
contract EscalationCouncil is IEscalationCouncil {
    enum Status {
        NONE,
        PENDING,
        EXECUTED,
        DENIED,
        REJECTED,
        CANCELLED,
        EXPIRED,
        INVALIDATED
    }

    uint256 public constant MAX_COUNCIL = 16;
    uint64 public constant MAX_EXPIRY = 30 days;

    error InvalidCouncil();
    error InvalidThreshold();
    error InvalidExpiry();
    /// @dev Same signature as the wallet's own error, so a payment above the threshold with no
    ///      council reads as a normal denial, not an unknown revert.
    error PaymentDenied(Reason reason);
    error EscalationMissing();
    error EscalationNotPending();
    error EscalationNotExpired();
    error NotCouncil();
    error NotWallet();
    error AlreadySigned();

    event CouncilConfigured(
        address indexed wallet, uint256 version, address[] council, uint8 threshold, uint64 expiry
    );
    event EscalationHeld(
        bytes32 indexed escalationId,
        address indexed wallet,
        address indexed agent,
        address token,
        address to,
        uint256 amount,
        uint256 expiresAt
    );
    event EscalationApproved(bytes32 indexed escalationId, address indexed member, uint256 count);
    event EscalationRejectVoted(
        bytes32 indexed escalationId, address indexed member, uint256 count
    );
    event EscalationSettled(bytes32 indexed escalationId, Status status, Reason reason);

    struct Council {
        uint8 threshold;
        uint64 expirySeconds;
        address[] members;
    }

    struct Escalation {
        address wallet;
        address agent;
        address token;
        address to;
        uint256 amount;
        bytes32 memo;
        uint64 expiresAt;
        uint8 threshold;
        uint8 approvals;
        Status status;
        uint256 councilVersion;
        /// @dev Members of the council this hold opened under, and rejection votes so far. Added
        ///      at the end so existing readers of the earlier fields keep their positions.
        uint8 size;
        uint8 rejections;
    }

    mapping(address wallet => Council) private _councils;
    mapping(address wallet => uint256) public councilVersion;
    mapping(address wallet => mapping(uint256 version => mapping(address => bool))) private
        _isMember;
    mapping(address wallet => uint256) public nonces;
    mapping(bytes32 escalationId => Escalation) private _escalations;
    mapping(bytes32 escalationId => mapping(address member => bool)) public approvedBy;
    mapping(bytes32 escalationId => mapping(address member => bool)) public rejectedBy;

    /// @inheritdoc IEscalationCouncil
    function configureWallet(address[] calldata council, uint8 threshold, uint64 expirySeconds)
        external
    {
        if (council.length == 0 || council.length > MAX_COUNCIL) revert InvalidCouncil();
        if (threshold == 0 || threshold > council.length) revert InvalidThreshold();
        if (expirySeconds == 0 || expirySeconds > MAX_EXPIRY) revert InvalidExpiry();

        uint256 version = ++councilVersion[msg.sender];
        for (uint256 i = 0; i < council.length; ++i) {
            address member = council[i];
            if (
                member == address(0) || member == msg.sender
                    || _isMember[msg.sender][version][member]
            ) {
                revert InvalidCouncil();
            }
            _isMember[msg.sender][version][member] = true;
        }
        _councils[msg.sender] =
            Council({ threshold: threshold, expirySeconds: expirySeconds, members: council });
        emit CouncilConfigured(msg.sender, version, council, threshold, expirySeconds);
    }

    /// @inheritdoc IEscalationCouncil
    function hold(address agent, address token, address to, uint256 amount, bytes32 memo)
        external
        returns (bytes32 escalationId)
    {
        Council storage council = _councils[msg.sender];
        if (council.threshold == 0) revert PaymentDenied(Reason.ESCALATION_THRESHOLD);

        uint256 nonce = ++nonces[msg.sender];
        escalationId = keccak256(abi.encode(block.chainid, address(this), msg.sender, nonce));
        uint64 expiresAt = uint64(block.timestamp + council.expirySeconds);
        _escalations[escalationId] = Escalation({
            wallet: msg.sender,
            agent: agent,
            token: token,
            to: to,
            amount: amount,
            memo: memo,
            expiresAt: expiresAt,
            threshold: council.threshold,
            approvals: 0,
            status: Status.PENDING,
            councilVersion: councilVersion[msg.sender],
            size: uint8(council.members.length),
            rejections: 0
        });
        emit EscalationHeld(escalationId, msg.sender, agent, token, to, amount, expiresAt);
    }

    /// @notice A council member approves. At the threshold the wallet pays or denies.
    function approve(bytes32 escalationId) external {
        Escalation storage e = _pending(escalationId);
        if (_settleIfStale(escalationId, e)) return;
        if (!_isMember[e.wallet][e.councilVersion][msg.sender]) revert NotCouncil();
        if (approvedBy[escalationId][msg.sender] || rejectedBy[escalationId][msg.sender]) {
            revert AlreadySigned();
        }

        approvedBy[escalationId][msg.sender] = true;
        uint8 count = ++e.approvals;
        emit EscalationApproved(escalationId, msg.sender, count);
        if (count < e.threshold) return;

        // Leaves PENDING before the wallet call, so a re-entrant approve fails the check.
        e.status = Status.EXECUTED;
        (bool executed, Reason reason) = IArcanumWallet(e.wallet)
            .releaseEscalated(escalationId, e.agent, e.token, e.to, e.amount, e.memo);
        if (!executed) e.status = Status.DENIED;
        emit EscalationSettled(escalationId, e.status, reason);
    }

    /// @notice A council member votes to reject. The hold closes as REJECTED once the rejections
    ///         leave too few members to reach the approval threshold; before that it stays open
    ///         and the others can still approve it. Each member votes once per hold.
    function reject(bytes32 escalationId) external {
        Escalation storage e = _pending(escalationId);
        if (_settleIfStale(escalationId, e)) return;
        if (!_isMember[e.wallet][e.councilVersion][msg.sender]) revert NotCouncil();
        if (approvedBy[escalationId][msg.sender] || rejectedBy[escalationId][msg.sender]) {
            revert AlreadySigned();
        }

        rejectedBy[escalationId][msg.sender] = true;
        uint8 count = ++e.rejections;
        emit EscalationRejectVoted(escalationId, msg.sender, count);
        // Approval can no longer reach the threshold when more than `size - threshold` reject.
        if (count < e.size - e.threshold + 1) return;
        e.status = Status.REJECTED;
        emit EscalationSettled(escalationId, Status.REJECTED, Reason.NONE);
    }

    /// @inheritdoc IEscalationCouncil
    function cancel(bytes32 escalationId) external {
        Escalation storage e = _pending(escalationId);
        if (msg.sender != e.wallet) revert NotWallet();
        e.status = Status.CANCELLED;
        emit EscalationSettled(escalationId, Status.CANCELLED, Reason.NONE);
    }

    /// @notice Anyone may settle an expired escalation.
    function sweepExpired(bytes32 escalationId) external {
        Escalation storage e = _pending(escalationId);
        if (block.timestamp < e.expiresAt) revert EscalationNotExpired();
        e.status = Status.EXPIRED;
        emit EscalationSettled(escalationId, Status.EXPIRED, Reason.NONE);
    }

    function getEscalation(bytes32 escalationId) external view returns (Escalation memory) {
        return _escalations[escalationId];
    }

    function councilOf(address wallet)
        external
        view
        returns (address[] memory members, uint8 threshold, uint64 expirySeconds)
    {
        Council storage council = _councils[wallet];
        return (council.members, council.threshold, council.expirySeconds);
    }

    function isMember(address wallet, address account) external view returns (bool) {
        return _isMember[wallet][councilVersion[wallet]][account];
    }

    function _settleIfStale(bytes32 escalationId, Escalation storage e) private returns (bool) {
        Status settled;
        if (block.timestamp >= e.expiresAt) {
            settled = Status.EXPIRED;
        } else if (e.councilVersion != councilVersion[e.wallet]) {
            settled = Status.INVALIDATED;
        } else {
            return false;
        }
        e.status = settled;
        emit EscalationSettled(escalationId, settled, Reason.NONE);
        return true;
    }

    function _pending(bytes32 escalationId) private view returns (Escalation storage e) {
        e = _escalations[escalationId];
        if (e.wallet == address(0)) revert EscalationMissing();
        if (e.status != Status.PENDING) revert EscalationNotPending();
    }
}
