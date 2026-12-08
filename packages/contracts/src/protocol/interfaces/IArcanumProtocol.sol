// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

/// @notice Outcome of the checks on one agent payment.
enum Verdict {
    ALLOW,
    ESCALATE,
    DENY,
    FREEZE
}

/// @notice Why a payment was not allowed. Append-only: indexers and SDKs decode the ordinal.
enum Reason {
    NONE,
    AGENT_INACTIVE,
    TOKEN_DISABLED,
    BLOCKED_VENDOR,
    ALLOWLIST_REQUIRED,
    CATEGORY_DISABLED,
    PER_TX_CAP,
    PER_VENDOR_CAP,
    WALLET_DAILY_CAP,
    WALLET_MONTHLY_CAP,
    AGENT_DAILY_CAP,
    AGENT_MONTHLY_CAP,
    ESCALATION_THRESHOLD,
    HOOK
}

/// @notice Who froze the wallet.
enum FreezeSource {
    POLICY,
    ORACLE,
    OWNER,
    GUARDIAN,
    HOOK
}

/// @notice Wallet-wide limits for one token, in that token's own units. All caps include fees.
struct TokenConfig {
    bool enabled;
    uint256 perTx;
    uint256 daily;
    uint256 monthly;
    /// @dev Payments above this go to the council. Zero disables escalation.
    uint256 escalationAbove;
}

/// @notice One agent session key.
struct AgentConfig {
    bool active;
    uint40 validAfter;
    uint40 validUntil;
    /// @dev Bit i set means vendor category i is allowed for registered vendors.
    uint256 categories;
    /// @dev When true the agent may pay registered, allowed vendors only.
    bool allowlistOnly;
}

/// @notice Limits for one agent and one token, in that token's units. All caps include fees.
struct AgentLimits {
    uint256 perTx;
    uint256 daily;
    uint256 monthly;
}

/// @notice One payment in a batch.
struct Payment {
    address token;
    address to;
    uint256 amount;
    bytes32 memo;
}

/// @notice Everything a rule hook sees about a payment.
struct PaymentContext {
    address wallet;
    address agent;
    address token;
    address to;
    uint256 amount;
    uint256 fee;
    bytes32 memo;
    bool release;
}

/// @notice A rule hook can only make a payment stricter.
interface IPaymentHook {
    /// @return verdict ALLOW to pass, or ESCALATE, DENY or FREEZE.
    function check(PaymentContext calldata context) external returns (Verdict verdict);
}

/// @notice Protocol fee and plans.
interface IFeeController {
    /// @notice Fee owed for an agent payment, and where it goes. Never above the hard maximum.
    function quote(address wallet, address token, uint256 amount)
        external
        view
        returns (uint256 fee, address recipient);

    /// @notice Records agent volume for the calling wallet. Called by the wallet on every payment.
    function record(address token, uint256 amount) external;

    /// @notice USDC on this chain.
    function usdc() external view returns (address);
}

/// @notice Holds payments above the escalation threshold until the council decides.
interface IEscalationCouncil {
    function configureWallet(address[] calldata council, uint8 threshold, uint64 expirySeconds)
        external;

    function hold(address agent, address token, address to, uint256 amount, bytes32 memo)
        external
        returns (bytes32 escalationId);

    function cancel(bytes32 escalationId) external;
}

/// @notice Keeps each wallet's guardians and runs their votes. Wallets accept only three calls
///         from it: freeze, veto of a scheduled owner action, and a matured recovery.
interface IGuardianModule {
    function configure(address[] calldata guardians, uint256 threshold, uint256 recoveryDelay)
        external;

    function isGuardian(address wallet, address account) external view returns (bool);

    /// @notice The shortest owner delay `wallet` may run: zero without guardians, otherwise their
    ///         recovery delay plus one day.
    function minOwnerDelay(address wallet) external view returns (uint256);

    /// @notice True while `wallet` has a recovery of the current guardian set whose delay has
    ///         passed and that nobody has executed or cancelled yet. The wallet runs no queued
    ///         action meanwhile, so a recovery that is due always lands before anything else.
    function maturedRecovery(address wallet) external view returns (bool);
}

/// @notice What a wallet reads from the factory that deployed it. The wallet takes its fee
///         controller and first modules from here, and installs only adapters and modules the
///         factory approved for that role (`kind`): a signature adapter, or one of the wallet's
///         module keys. An address approved for one role is not approved for another.
interface IArcanumFactory {
    function feeController() external view returns (IFeeController);

    function defaults()
        external
        view
        returns (
            IEscalationCouncil escalationManager,
            address vendorRegistry,
            address anomalyOracle,
            IGuardianModule guardianModule
        );

    function isApproved(bytes32 kind, address target) external view returns (bool);
}

/// @notice Builds a signable hash from structured parameters and states what it authorises.
interface ISignatureAdapter {
    /// @dev `verifier` is the only contract that may check the hash through ERC-1271 (the token
    ///      for EIP-3009), or zero when the verifier checks offchain and its caller is unknown.
    struct Authorization {
        bytes32 hash;
        address token;
        address recipient;
        uint256 amount;
        uint256 expiry;
        address verifier;
    }

    function build(address wallet, bytes calldata params)
        external
        view
        returns (Authorization memory authorization);
}

/// @notice The wallet surface other protocol contracts call.
interface IArcanumWallet {
    function owner() external view returns (address);

    function frozen() external view returns (bool);

    function ownerDelay() external view returns (uint256);

    function queueEpoch() external view returns (uint256);

    function cancelQueued() external;

    function anomalyOracle() external view returns (address);

    function anomalyFreezeThresholdBps() external view returns (uint256);

    function triggerFreeze(bytes calldata reason) external;

    function freeze(bytes calldata reason) external;

    function vetoAction(bytes32 id) external;

    function recoverOwnership(address newOwner) external;

    function queuedEta(bytes32 id) external view returns (uint256);

    function releaseEscalated(
        bytes32 escalationId,
        address agent,
        address token,
        address to,
        uint256 amount,
        bytes32 memo
    ) external returns (bool executed, Reason reason);
}
