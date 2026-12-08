// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@solady/utils/ReentrancyGuard.sol";

import { IVendorRegistry } from "../interfaces/IVendorRegistry.sol";
import {
    AgentConfig,
    AgentLimits,
    FreezeSource,
    IArcanumFactory,
    IArcanumWallet,
    IEscalationCouncil,
    IFeeController,
    IGuardianModule,
    IPaymentHook,
    ISignatureAdapter,
    Payment,
    PaymentContext,
    Reason,
    TokenConfig,
    Verdict
} from "./interfaces/IArcanumProtocol.sol";
import { FeeMath } from "./libraries/FeeMath.sol";
import { RollingWindow } from "./libraries/RollingWindow.sol";

/// @notice Non-custodial wallet whose agents can only pay inside rules the owner set.
/// @dev Money leaves through four fixed paths: agent payments (`pay`, `payBatch`),
///      escalated releases approved by the council, signed authorizations built by an installed
///      adapter, and owner exits (`withdraw`, `ownerCall`). Every agent path runs the same checks
///      and is counted against the same rolling limits before funds move. There is no proxy, no
///      `delegatecall` and no upgrade path.
///
///      Owner delay: while `ownerDelay` is non-zero, owner actions that weaken security only run
///      through `schedule` and `execute`, and guardians reaching their threshold can veto them.
///      Actions that only tighten security stay immediate. With the delay off the owner acts
///      directly, exactly like a plain wallet owner.
contract ArcanumWallet is IArcanumWallet, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using RollingWindow for RollingWindow.Window;

    // ---------------------------------------------------------------- constants

    bytes4 private constant ERC1271_MAGIC = 0x1626ba7e;
    bytes4 private constant ERC1271_INVALID = 0xffffffff;
    uint256 private constant MIN_OWNER_DELAY = 1 hours;
    uint256 private constant MAX_OWNER_DELAY = 30 days;
    uint256 private constant MAX_HOOKS = 8;
    uint256 private constant HOOK_GAS = 300_000;
    /// @dev Short on purpose: a hash's spend is counted when it is approved, so its use must fall
    ///      within roughly the same window. Outflow through signatures in any 24 hours is bounded
    ///      by approvals in the surrounding 25 hours.
    uint256 private constant MAX_SIGNATURE_LIFETIME = 1 hours;
    uint256 private constant MAX_CATEGORY = 4;
    /// @dev Gas the fee transfer may use. A real Arc USDC transfer to a cold recipient costs about
    ///      54,000 (measured on mainnet, 74,622 with the 21,000 transaction base), so this leaves
    ///      almost four times that. A fixed stipend keeps an agent from starving the fee leg by
    ///      choosing its gas limit, and keeps a token that burns its gas from taking the payment
    ///      with it. A token whose fee transfer needs more than this simply never pays a fee.
    uint256 private constant FEE_GAS = 200_000;

    bytes32 public constant ESCALATION_MANAGER = keccak256("ARCANUM_ESCALATION_MANAGER");
    bytes32 public constant VENDOR_REGISTRY = keccak256("ARCANUM_VENDOR_REGISTRY");
    bytes32 public constant ANOMALY_ORACLE = keccak256("ARCANUM_ANOMALY_ORACLE");
    bytes32 public constant GUARDIAN_MODULE = keccak256("ARCANUM_GUARDIAN_MODULE");
    bytes32 public constant SIGNATURE_ADAPTER = keccak256("ARCANUM_SIGNATURE_ADAPTER");

    // ---------------------------------------------------------------- errors

    error NotOwner();
    error NotAuthorized();
    error NotAgent();
    error NotGuardian();
    error NotEscalationManager();
    error NotAnomalyOracle();
    error Frozen();
    error ZeroAddress();
    error ZeroAmount();
    error NotContract();
    error InvalidConfig();
    error PaymentDenied(Reason reason);
    error BatchItemRejected(uint256 index, Verdict verdict, Reason reason);
    error UnsupportedToken();
    error AllowanceExceeded();
    error NotQueued();
    error NotReady();
    error AdapterNotInstalled();
    error SignatureExpiryInvalid();
    error UnknownModule();
    error NotApproved();
    error RecoveryMatured();

    // ---------------------------------------------------------------- events

    event OwnershipTransferStarted(address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event TokenConfigured(address indexed token, TokenConfig config);
    event AgentConfigured(address indexed agent, AgentConfig config);
    event AgentLimitsConfigured(address indexed agent, address indexed token, AgentLimits limits);
    event AgentRemoved(address indexed agent);
    event PaymentExecuted(
        address indexed agent,
        address indexed token,
        address indexed to,
        uint256 amount,
        uint256 fee,
        bytes32 memo,
        bytes32 escalationId
    );
    event PaymentEscalated(
        bytes32 indexed escalationId,
        address indexed agent,
        address indexed token,
        address to,
        uint256 amount,
        bytes32 memo
    );
    event WalletFrozen(FreezeSource source, Reason reason, address by, bytes data);
    event WalletUnfrozen();
    event OwnerWithdrawal(address indexed token, address indexed to, uint256 amount);
    event OwnerCall(address indexed target, bytes4 selector);
    event ActionScheduled(bytes32 indexed id, uint256 nonce, uint256 eta, bytes data);
    event ActionExecuted(bytes32 indexed id);
    event ActionCancelled(bytes32 indexed id);
    event ActionVetoed(bytes32 indexed id);
    /// @notice Guardians at their threshold cancelled every queued action at once.
    event QueueCancelled(uint256 epoch);
    event OwnerDelaySet(uint256 delay);
    event InstantAllowanceSet(address indexed token, uint256 amount);
    event ModuleRotated(bytes32 indexed module, address module_);
    event HookAdded(address indexed hook);
    event HookRemoved(address indexed hook);
    event AdapterSet(address indexed adapter, bool installed);
    event FlagsSet(bool requireAllowlist, bool freezeOnBlockedVendor);
    event AnomalyThresholdSet(uint256 thresholdBps);
    event SignatureApproved(
        bytes32 indexed hash,
        address indexed agent,
        address indexed token,
        address recipient,
        uint256 amount,
        uint256 fee,
        uint256 expiry
    );
    event SignatureRevoked(bytes32 indexed hash);
    /// @notice Every approved signature stopped being valid: the owner revoked all of them, or
    ///         a rule they were checked against changed.
    event SignaturesRetired(uint256 epoch);

    // ---------------------------------------------------------------- storage

    IFeeController public immutable feeController;
    /// @notice The factory that deployed this wallet. Only adapters and modules it lists as
    ///         approved (set by the protocol timelock) can be installed.
    IArcanumFactory public immutable factory;

    address public owner;
    address public pendingOwner;
    bool public frozen;
    /// @dev True while the current freeze came only from the anomaly oracle. Any other source
    ///      clears it, so only a freeze nobody but the oracle asked for is owner-clearable at once.
    bool public oracleFrozen;

    IEscalationCouncil public escalationManager;
    IVendorRegistry public vendorRegistry;
    address public anomalyOracle;
    uint256 public anomalyFreezeThresholdBps;
    bool public requireAllowlist;
    bool public freezeOnBlockedVendor;

    mapping(address token => TokenConfig) private _tokens;
    mapping(address token => RollingWindow.Window) private _walletDay;
    mapping(address token => RollingWindow.Window) private _walletMonth;

    uint256 public agentEpoch;
    mapping(address agent => AgentConfig) private _agents;
    mapping(address agent => uint256) private _agentEpochOf;
    mapping(address agent => mapping(address token => AgentLimits)) private _agentLimits;
    mapping(address agent => mapping(address token => RollingWindow.Window)) private _agentDay;
    mapping(address agent => mapping(address token => RollingWindow.Window)) private _agentMonth;

    address[] private _hooks;

    uint256 public ownerDelay;
    mapping(address token => uint256) public instantAllowance;
    mapping(address token => RollingWindow.Window) private _ownerDay;
    uint256 public queueNonce;
    uint256 public queueEpoch;
    mapping(bytes32 id => uint256 eta) public queuedEta;

    /// @notice Holds this wallet's guardians, their votes and recoveries.
    IGuardianModule public guardianModule;

    struct SignedAuthorization {
        address agent;
        uint40 expiry;
        uint48 epoch;
        address adapter;
        address token;
        address recipient;
        address verifier;
    }

    /// @notice Bumped by the owner to invalidate every approved signature at once.
    uint256 public signatureEpoch;
    mapping(address adapter => bool) public isAdapter;
    mapping(bytes32 hash => SignedAuthorization) public signedAuthorizations;

    // ---------------------------------------------------------------- setup

    /// @dev Deployed by the factory, which is `msg.sender`. The fee controller and first modules
    ///      are read from it, so the wallet's address depends only on the factory, the creator,
    ///      the owner and the salt, never on module defaults that may change before creation.
    constructor(address owner_) {
        if (owner_ == address(0)) revert ZeroAddress();
        IArcanumFactory factory_ = IArcanumFactory(msg.sender);
        IFeeController feeController_ = factory_.feeController();
        (
            IEscalationCouncil escalationManager_,
            address vendorRegistry_,
            address anomalyOracle_,
            IGuardianModule guardianModule_
        ) = factory_.defaults();
        _requireContract(address(feeController_));
        _requireContract(address(escalationManager_));
        _requireContract(vendorRegistry_);
        _requireContract(anomalyOracle_);
        _requireContract(address(guardianModule_));
        owner = owner_;
        factory = factory_;
        feeController = feeController_;
        escalationManager = escalationManager_;
        vendorRegistry = IVendorRegistry(vendorRegistry_);
        anomalyOracle = anomalyOracle_;
        guardianModule = guardianModule_;
        anomalyFreezeThresholdBps = 500;
        agentEpoch = 1;
        emit OwnershipTransferred(address(0), owner_);
    }

    // ---------------------------------------------------------------- access

    /// @dev Tightening actions: always immediate for the owner (or a scheduled action).
    modifier onlyOwner() {
        _requireOwnerAuth();
        _;
    }

    /// @dev Weakening actions: the owner directly while the delay is off, otherwise only a
    ///      matured scheduled action (which calls back into this contract).
    modifier onlyOwnerDelayed() {
        _requireDelayedAuth();
        _;
    }

    // ---------------------------------------------------------------- agent payments

    /// @notice Pays `amount` of `token` to `to` on behalf of the calling agent.
    /// @return verdict ALLOW (paid), ESCALATE (held for the council) or FREEZE (wallet frozen).
    ///         Denied payments revert with the reason.
    function pay(address token, address to, uint256 amount, bytes32 memo)
        external
        nonReentrant
        returns (Verdict verdict, bytes32 escalationId)
    {
        _requireAgent(msg.sender);
        Reason reason;
        uint256 fee;
        address recipient;
        (verdict, reason, fee, recipient) = _evaluate(msg.sender, token, to, amount, memo, false);

        if (verdict == Verdict.ALLOW) {
            fee = _settle(msg.sender, token, to, amount, recipient, fee);
            emit PaymentExecuted(msg.sender, token, to, amount, fee, memo, bytes32(0));
        } else if (verdict == Verdict.ESCALATE) {
            escalationId = escalationManager.hold(msg.sender, token, to, amount, memo);
            emit PaymentEscalated(escalationId, msg.sender, token, to, amount, memo);
        } else if (verdict == Verdict.FREEZE) {
            _freeze(FreezeSource.POLICY, reason, abi.encode(token, to, amount));
        } else {
            revert PaymentDenied(reason);
        }
    }

    /// @notice Pays several payments in order. Every item must be allowed outright, or nothing
    ///         is paid. One exception: an item that gets a FREEZE verdict freezes the wallet and
    ///         ends the batch without reverting, so the freeze sticks; items before it stay paid.
    function payBatch(Payment[] calldata payments) external nonReentrant {
        _requireAgent(msg.sender);
        for (uint256 i = 0; i < payments.length; ++i) {
            Payment calldata p = payments[i];
            (Verdict verdict, Reason reason, uint256 fee, address recipient) =
                _evaluate(msg.sender, p.token, p.to, p.amount, p.memo, false);
            if (verdict == Verdict.FREEZE) {
                _freeze(FreezeSource.POLICY, reason, abi.encode(p.token, p.to, p.amount));
                return;
            }
            if (verdict != Verdict.ALLOW) {
                revert BatchItemRejected(i, verdict, reason);
            }
            fee = _settle(msg.sender, p.token, p.to, p.amount, recipient, fee);
            emit PaymentExecuted(msg.sender, p.token, p.to, p.amount, fee, p.memo, bytes32(0));
        }
    }

    /// @notice Releases a payment the council approved. Every rule except the escalation
    ///         threshold is checked again now.
    function releaseEscalated(
        bytes32 escalationId,
        address agent,
        address token,
        address to,
        uint256 amount,
        bytes32 memo
    ) external nonReentrant returns (bool executed, Reason reason) {
        if (msg.sender != address(escalationManager)) revert NotEscalationManager();
        if (!_agentValid(agent)) return (false, Reason.AGENT_INACTIVE);

        Verdict verdict;
        uint256 fee;
        address recipient;
        (verdict, reason, fee, recipient) = _evaluate(agent, token, to, amount, memo, true);
        if (verdict == Verdict.ALLOW) {
            fee = _settle(agent, token, to, amount, recipient, fee);
            emit PaymentExecuted(agent, token, to, amount, fee, memo, escalationId);
            return (true, Reason.NONE);
        }
        if (verdict == Verdict.FREEZE) {
            _freeze(FreezeSource.POLICY, reason, abi.encode(escalationId));
        }
        return (false, reason);
    }

    // ---------------------------------------------------------------- signed authorizations

    /// @notice Approves a signature hash built by an installed adapter, after running the full
    ///         payment checks for what it authorises and paying its fee now. The adapter must
    ///         still be approved by the factory: the wallet relies on it to bind the hash to the
    ///         token, recipient and amount it reports. Returns zero if the checks froze the wallet.
    ///         Its amount counts toward fee volume now, whether or not it is ever used.
    function approveSignature(address adapter, bytes calldata params)
        external
        nonReentrant
        returns (bytes32 hash)
    {
        _requireAgent(msg.sender);
        if (!isAdapter[adapter]) revert AdapterNotInstalled();
        _requireApproved(SIGNATURE_ADAPTER, adapter);
        ISignatureAdapter.Authorization memory auth =
            ISignatureAdapter(adapter).build(address(this), params);
        if (
            auth.expiry <= block.timestamp || auth.expiry > block.timestamp + MAX_SIGNATURE_LIFETIME
        ) {
            revert SignatureExpiryInvalid();
        }
        if (auth.hash == bytes32(0) || signedAuthorizations[auth.hash].agent != address(0)) {
            revert InvalidConfig();
        }

        (Verdict verdict, Reason reason, uint256 fee, address recipient) =
            _evaluate(msg.sender, auth.token, auth.recipient, auth.amount, auth.hash, false);
        if (verdict == Verdict.FREEZE) {
            _freeze(FreezeSource.POLICY, reason, abi.encode(auth.hash));
            return bytes32(0);
        }
        if (verdict != Verdict.ALLOW) revert PaymentDenied(reason);
        _countSpend(msg.sender, auth.token, auth.amount);
        // Counted toward fee volume now, like the spend: the hash is redeemed offchain, where
        // nothing could record it, and later quotes must see the free allowance already used.
        _recordVolume(auth.token, auth.amount);
        fee = _payFee(msg.sender, auth.token, recipient, fee);

        hash = auth.hash;
        signedAuthorizations[hash] = SignedAuthorization({
            agent: msg.sender,
            expiry: uint40(auth.expiry),
            epoch: uint48(signatureEpoch),
            adapter: adapter,
            token: auth.token,
            recipient: auth.recipient,
            verifier: auth.verifier
        });
        emit SignatureApproved(
            hash, msg.sender, auth.token, auth.recipient, auth.amount, fee, auth.expiry
        );
    }

    /// @notice Withdraws an approved hash immediately. The spend stays counted, because the
    ///         signature may already have been used. The record is kept as a tombstone (expired,
    ///         agent set) so the same hash can never be approved again; this also works for a hash
    ///         that was not approved yet.
    function revokeSignature(bytes32 hash) external onlyOwner {
        SignedAuthorization storage auth = signedAuthorizations[hash];
        if (auth.agent == address(0)) auth.agent = address(1);
        auth.expiry = 0;
        emit SignatureRevoked(hash);
    }

    /// @notice Invalidates every approved signature at once. The spends stay counted.
    function revokeAllSignatures() external onlyOwner {
        _retireSignatures();
    }

    /// @notice ERC-1271. Valid only for a hash this wallet approved and only while everything it
    ///         was approved under still holds: unexpired, wallet not frozen, agent still active,
    ///         adapter still installed and approved, token still enabled, recipient not blocked,
    ///         the caller is the verifier the adapter named (if any), and no revoke-all or payment
    ///         rule change since. Every change to limits, agents,
    ///         flags, hooks, modules or vendor entries (through `ownerCall`) counts as a revoke-all,
    ///         so a hash approved under looser rules never outlives them.
    function isValidSignature(bytes32 hash, bytes calldata) external view returns (bytes4) {
        SignedAuthorization memory auth = signedAuthorizations[hash];
        if (
            auth.agent == address(0) || frozen || block.timestamp > auth.expiry
                || auth.epoch != signatureEpoch || !_agentValid(auth.agent)
                || !isAdapter[auth.adapter] || !_tokens[auth.token].enabled
                || vendorRegistry.isBlockedFor(address(this), auth.recipient)
                || !_approved(SIGNATURE_ADAPTER, auth.adapter)
                || (auth.verifier != address(0) && msg.sender != auth.verifier)
        ) {
            return ERC1271_INVALID;
        }
        return ERC1271_MAGIC;
    }

    /// @notice ERC-165: ERC-165 itself and ERC-1271.
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x01ffc9a7 || interfaceId == 0x1626ba7e;
    }

    // ---------------------------------------------------------------- freeze

    /// @notice Freeze requested by the anomaly oracle the wallet opted into.
    function triggerFreeze(bytes calldata reason) external {
        if (anomalyOracle == address(0) || msg.sender != anomalyOracle) revert NotAnomalyOracle();
        _freeze(FreezeSource.ORACLE, Reason.NONE, reason);
    }

    /// @notice Freezes agent activity. The owner may freeze directly; any single guardian
    ///         freezes through the guardian module.
    function freeze(bytes calldata reason) external {
        if (msg.sender == owner || msg.sender == address(this)) {
            _freeze(FreezeSource.OWNER, Reason.NONE, reason);
        } else if (msg.sender == address(guardianModule)) {
            _freeze(FreezeSource.GUARDIAN, Reason.NONE, reason);
        } else {
            revert NotAuthorized();
        }
    }

    /// @notice Clears a freeze. A freeze that came only from the anomaly oracle clears at once
    ///         for the owner (one false score must not halt agents for the whole owner delay);
    ///         a guardian, owner or policy freeze waits the owner delay like any loosening.
    function unfreeze() external {
        if (oracleFrozen) _requireOwnerAuth();
        else _requireDelayedAuth();
        frozen = false;
        oracleFrozen = false;
        emit WalletUnfrozen();
    }

    // ---------------------------------------------------------------- owner exits

    /// @notice Moves any ERC-20 out. While the owner delay is on, a direct call is limited to the
    ///         token's instant allowance per rolling 24 hours; larger amounts are scheduled.
    function withdraw(address token, address to, uint256 amount) external nonReentrant {
        if (to == address(0) || token == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (msg.sender != address(this)) {
            if (msg.sender != owner) revert NotOwner();
            if (ownerDelay != 0) {
                RollingWindow.Window storage window = _ownerDay[token];
                uint256 used = window.roll(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
                if (used + amount > instantAllowance[token]) revert AllowanceExceeded();
                window.add(amount, RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
            }
        }
        IERC20(token).safeTransfer(to, amount);
        emit OwnerWithdrawal(token, to, amount);
    }

    /// @notice Any other call the owner needs, for example withdrawing a Gateway balance.
    ///         Always delayed while the owner delay is on. Agents can never reach it.
    function ownerCall(address target, bytes calldata data)
        external
        onlyOwnerDelayed
        nonReentrant
        returns (bytes memory result)
    {
        // The fee controller is excluded so recorded volume (which sets the fee tier) only
        // ever comes from real agent payments.
        if (target == address(this) || target == address(feeController)) revert InvalidConfig();
        _requireContract(target);
        // Vendor entries, the council and guardians all change through here, so outstanding
        // signatures are retired in case the call tightened the rules they were approved under.
        _retireSignatures();
        bool ok;
        (ok, result) = target.call(data);
        if (!ok) _bubble(result);
        emit OwnerCall(target, bytes4(data));
    }

    // ---------------------------------------------------------------- owner delay queue

    /// @notice Schedules a call on this wallet to run after the owner delay.
    function schedule(bytes calldata data) external returns (bytes32 id, uint256 eta) {
        if (msg.sender != owner) revert NotOwner();
        if (ownerDelay == 0) revert InvalidConfig();
        uint256 nonce = ++queueNonce;
        id = _actionId(nonce, data);
        eta = block.timestamp + ownerDelay;
        queuedEta[id] = eta;
        emit ActionScheduled(id, nonce, eta, data);
    }

    /// @notice Runs a matured scheduled call. Anyone may execute, but not from inside a payment,
    ///         so a hook or token callback cannot change the rules after a payment was checked.
    function execute(uint256 nonce, bytes calldata data)
        external
        nonReadReentrant
        returns (bytes memory result)
    {
        // A due guardian recovery goes first: anyone can execute it at once (it wipes the queue),
        // so a queued action maturing at the same second or later never gets ahead of it.
        if (guardianModule.maturedRecovery(address(this))) revert RecoveryMatured();
        bytes32 id = _actionId(nonce, data);
        uint256 eta = queuedEta[id];
        if (eta == 0) revert NotQueued();
        if (block.timestamp < eta) revert NotReady();
        delete queuedEta[id];
        bool ok;
        (ok, result) = address(this).call(data);
        if (!ok) _bubble(result);
        emit ActionExecuted(id);
    }

    function cancel(bytes32 id) external {
        if (msg.sender != owner) revert NotOwner();
        if (queuedEta[id] == 0) revert NotQueued();
        delete queuedEta[id];
        emit ActionCancelled(id);
    }

    /// @notice Cancels a scheduled owner action once guardians reached their veto threshold.
    function vetoAction(bytes32 id) external {
        if (msg.sender != address(guardianModule)) revert NotGuardian();
        if (queuedEta[id] == 0) revert NotQueued();
        delete queuedEta[id];
        emit ActionVetoed(id);
    }

    /// @notice Cancels every queued owner action at once: ids carry the queue epoch, so none of
    ///         them can run any more. Only the guardian module calls this, at its threshold.
    function cancelQueued() external {
        if (msg.sender != address(guardianModule)) revert NotGuardian();
        emit QueueCancelled(++queueEpoch);
    }

    /// @notice Turning the delay on or lengthening it is immediate; shortening it is delayed.
    ///         A zero USDC instant allowance is allowed: every withdrawal is then scheduled, and
    ///         guardians at their threshold can veto it. Pick that only on purpose.
    function setOwnerDelay(uint256 delay) external {
        if (delay != 0) {
            if (delay < MIN_OWNER_DELAY || delay > MAX_OWNER_DELAY) revert InvalidConfig();
            // While guardians exist the delay must outlast their recovery by a day, so a recovery
            // started when a thief's first queued action appears lands before that action does.
            if (delay < guardianModule.minOwnerDelay(address(this))) revert InvalidConfig();
        }
        if (delay < ownerDelay) _requireDelayedAuth();
        else _requireOwnerAuth();
        ownerDelay = delay;
        emit OwnerDelaySet(delay);
    }

    /// @notice Lowering an instant allowance is immediate; raising it is delayed.
    function setInstantAllowance(address token, uint256 amount) external {
        if (amount > instantAllowance[token]) _requireDelayedAuth();
        else _requireOwnerAuth();
        instantAllowance[token] = amount;
        emit InstantAllowanceSet(token, amount);
    }

    // ---------------------------------------------------------------- guardians and recovery
    //
    // Guardians, the escalation council and vendor allowlist entries are configured through
    // `ownerCall` to the module concerned (GuardianModule.configure,
    // EscalationCouncil.configureWallet, VendorRegistry.addVendor / removeVendor). Those
    // changes can weaken security, so they carry the same delay as every other weakening action.

    /// @notice Hands ownership to the candidate of a matured guardian recovery. Scheduled owner
    ///         actions are cancelled and every agent and approved signature is paused. The owner
    ///         delay is switched off, so the recovered owner can undo at once anything the
    ///         previous key set up (a long delay, a tiny instant allowance, hooks, adapters,
    ///         modules, external approvals, a freeze) and turn the delay back on afterwards.
    function recoverOwnership(address newOwner) external {
        if (msg.sender != address(guardianModule)) revert NotGuardian();
        if (newOwner == address(0)) revert ZeroAddress();
        address previous = owner;
        owner = newOwner;
        pendingOwner = address(0);
        ++queueEpoch;
        ++agentEpoch;
        ownerDelay = 0;
        emit OwnerDelaySet(0);
        emit OwnershipTransferred(previous, newOwner);
    }

    // ---------------------------------------------------------------- tokens and agents

    /// @notice Sets a token's wallet-wide limits. Lowering limits or disabling is immediate;
    ///         enabling or raising any limit is delayed.
    function setToken(address token, TokenConfig calldata config) external {
        _requireContract(token);
        if (config.enabled) {
            if (
                config.perTx == 0 || config.daily < config.perTx || config.monthly < config.daily
                    || (config.escalationAbove != 0 && config.escalationAbove >= config.perTx)
            ) revert InvalidConfig();
        }
        TokenConfig memory old = _tokens[token];
        bool weakens = config.enabled
            && (!old.enabled
                || config.perTx > old.perTx
                || config.daily > old.daily
                || config.monthly > old.monthly
                || _escalationLooser(config.escalationAbove, old.escalationAbove));
        if (weakens) _requireDelayedAuth();
        else _requireOwnerAuth();
        _tokens[token] = config;
        _retireSignatures();
        emit TokenConfigured(token, config);
    }

    /// @notice Adds or updates an agent. Delayed while the owner delay is on.
    function setAgent(address agent, AgentConfig calldata config) external onlyOwnerDelayed {
        if (agent == address(0) || agent == owner || agent == address(this)) {
            revert InvalidConfig();
        }
        if (!config.active) revert InvalidConfig();
        if (config.validUntil != 0 && config.validUntil <= config.validAfter) {
            revert InvalidConfig();
        }
        _agents[agent] = config;
        _agentEpochOf[agent] = agentEpoch;
        _retireSignatures();
        emit AgentConfigured(agent, config);
    }

    /// @notice Sets an agent's limits for one token. Lowering is immediate; raising is delayed.
    function setAgentLimits(address agent, address token, AgentLimits calldata limits) external {
        if (limits.perTx != 0 && (limits.daily < limits.perTx || limits.monthly < limits.daily)) {
            revert InvalidConfig();
        }
        AgentLimits memory old = _agentLimits[agent][token];
        bool weakens =
            limits.perTx > old.perTx || limits.daily > old.daily || limits.monthly > old.monthly;
        if (weakens) _requireDelayedAuth();
        else _requireOwnerAuth();
        _agentLimits[agent][token] = limits;
        _retireSignatures();
        emit AgentLimitsConfigured(agent, token, limits);
    }

    /// @notice Removes an agent immediately.
    function removeAgent(address agent) external onlyOwner {
        delete _agents[agent];
        emit AgentRemoved(agent);
    }

    // ---------------------------------------------------------------- vendors, rules, modules

    /// @notice Blocking a vendor tightens, so it is immediate.
    function blockVendor(address vendor) external onlyOwner {
        vendorRegistry.blockVendor(vendor);
    }

    /// @notice Turning either flag on is immediate; turning one off is delayed.
    function setFlags(bool requireAllowlist_, bool freezeOnBlockedVendor_) external {
        bool weakens = (requireAllowlist && !requireAllowlist_)
            || (freezeOnBlockedVendor && !freezeOnBlockedVendor_);
        if (weakens) _requireDelayedAuth();
        else _requireOwnerAuth();
        requireAllowlist = requireAllowlist_;
        freezeOnBlockedVendor = freezeOnBlockedVendor_;
        _retireSignatures();
        emit FlagsSet(requireAllowlist_, freezeOnBlockedVendor_);
    }

    /// @notice Adding a rule hook is immediate: hooks can only make payments stricter.
    function addHook(address hook) external onlyOwner {
        _requireContract(hook);
        if (_hooks.length >= MAX_HOOKS) revert InvalidConfig();
        for (uint256 i = 0; i < _hooks.length; ++i) {
            if (_hooks[i] == hook) revert InvalidConfig();
        }
        _hooks.push(hook);
        _retireSignatures();
        emit HookAdded(hook);
    }

    function removeHook(address hook) external onlyOwnerDelayed {
        uint256 length = _hooks.length;
        for (uint256 i = 0; i < length; ++i) {
            if (_hooks[i] == hook) {
                _hooks[i] = _hooks[length - 1];
                _hooks.pop();
                _retireSignatures();
                emit HookRemoved(hook);
                return;
            }
        }
        revert InvalidConfig();
    }

    function hooks() external view returns (address[] memory) {
        return _hooks;
    }

    /// @notice Installing a signature adapter is delayed and only works for adapters the factory
    ///         approved; uninstalling is immediate.
    function setAdapter(address adapter, bool installed) external {
        if (installed) {
            _requireApproved(SIGNATURE_ADAPTER, adapter);
            _requireDelayedAuth();
        } else {
            _requireOwnerAuth();
        }
        isAdapter[adapter] = installed;
        // Either way, so reinstalling an adapter never brings its old signatures back.
        _retireSignatures();
        emit AdapterSet(adapter, installed);
    }

    /// @notice Points the wallet at a different module the factory approved. Delayed while the
    ///         owner delay is on. The oracle may be set to zero, which opts the wallet out of
    ///         oracle freezes.
    function rotateModule(bytes32 module, address newModule) external onlyOwnerDelayed {
        // The module key is also the role it must be approved for, so an unknown key fails here.
        if (module != ANOMALY_ORACLE || newModule != address(0)) {
            _requireApproved(module, newModule);
        }
        if (module == ESCALATION_MANAGER) {
            escalationManager = IEscalationCouncil(newModule);
        } else if (module == VENDOR_REGISTRY) {
            vendorRegistry = IVendorRegistry(newModule);
        } else if (module == ANOMALY_ORACLE) {
            anomalyOracle = newModule;
        } else if (module == GUARDIAN_MODULE) {
            guardianModule = IGuardianModule(newModule);
        } else {
            revert UnknownModule();
        }
        _retireSignatures();
        emit ModuleRotated(module, newModule);
    }

    /// @notice Lowering the oracle threshold is immediate; raising it is delayed.
    function setAnomalyFreezeThresholdBps(uint256 thresholdBps) external {
        if (thresholdBps > anomalyFreezeThresholdBps) _requireDelayedAuth();
        else _requireOwnerAuth();
        anomalyFreezeThresholdBps = thresholdBps;
        emit AnomalyThresholdSet(thresholdBps);
    }

    function cancelEscalation(bytes32 escalationId) external onlyOwner {
        escalationManager.cancel(escalationId);
    }

    // ---------------------------------------------------------------- ownership

    function transferOwnership(address newOwner) external onlyOwnerDelayed {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotAuthorized();
        if (guardianModule.isGuardian(address(this), msg.sender)) revert InvalidConfig();
        address previous = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        ++queueEpoch;
        emit OwnershipTransferred(previous, msg.sender);
    }

    // ---------------------------------------------------------------- views

    function tokenConfig(address token) external view returns (TokenConfig memory) {
        return _tokens[token];
    }

    function agentConfig(address agent)
        external
        view
        returns (AgentConfig memory config, bool valid)
    {
        return (_agents[agent], _agentValid(agent));
    }

    function agentLimits(address agent, address token) external view returns (AgentLimits memory) {
        return _agentLimits[agent][token];
    }

    /// @notice Agent spend (fees included) in the last 24 hours and 30 days for one token.
    function agentSpent(address agent, address token)
        external
        view
        returns (uint256 day, uint256 month)
    {
        day = _agentDay[agent][token].peek(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        month = _agentMonth[agent][token].peek(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
    }

    /// @notice Wallet-wide agent spend (fees included) in the last 24 hours and 30 days.
    function walletSpent(address token) external view returns (uint256 day, uint256 month) {
        day = _walletDay[token].peek(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        month = _walletMonth[token].peek(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
    }

    /// @notice Owner direct withdrawals in the last 24 hours, counted while the delay is on.
    function ownerWithdrawn(address token) external view returns (uint256) {
        return _ownerDay[token].peek(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
    }

    // ---------------------------------------------------------------- internals

    function _evaluate(
        address agent,
        address token,
        address to,
        uint256 amount,
        bytes32 memo,
        bool release
    ) private returns (Verdict, Reason, uint256 fee, address recipient) {
        if (frozen) revert Frozen();
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (to == address(this)) revert InvalidConfig();
        if (!_tokens[token].enabled) return (Verdict.DENY, Reason.TOKEN_DISABLED, 0, address(0));

        AgentConfig memory config = _agents[agent];
        IVendorRegistry.Vendor memory vendor = vendorRegistry.getVendorFor(address(this), to);
        if (vendor.blocked) {
            return (
                freezeOnBlockedVendor ? Verdict.FREEZE : Verdict.DENY,
                Reason.BLOCKED_VENDOR,
                0,
                address(0)
            );
        }
        if ((requireAllowlist || config.allowlistOnly) && !vendor.allowed) {
            return (Verdict.DENY, Reason.ALLOWLIST_REQUIRED, 0, address(0));
        }
        if (vendor.allowed) {
            if (vendor.category > MAX_CATEGORY || (config.categories >> vendor.category) & 1 == 0) {
                return (Verdict.DENY, Reason.CATEGORY_DISABLED, 0, address(0));
            }
            if (vendor.perVendorCap != 0 && amount > vendor.perVendorCap) {
                return (Verdict.DENY, Reason.PER_VENDOR_CAP, 0, address(0));
            }
        }

        // A faulty fee controller can never block payments or take more than the ceiling.
        try feeController.quote(address(this), token, amount) returns (uint256 f, address r) {
            (fee, recipient) = (f, r);
        } catch { }
        fee = FeeMath.clamp(amount, fee);
        if (recipient == address(0)) fee = 0;

        Reason limitReason = _checkLimits(agent, token, amount + fee);
        if (limitReason != Reason.NONE) return (Verdict.DENY, limitReason, 0, address(0));

        uint256 escalationAbove = _tokens[token].escalationAbove;
        Verdict verdict = Verdict.ALLOW;
        Reason reason = Reason.NONE;
        if (!release && escalationAbove != 0 && amount > escalationAbove) {
            verdict = Verdict.ESCALATE;
            reason = Reason.ESCALATION_THRESHOLD;
        }

        Verdict hookVerdict = _runHooks(
            PaymentContext({
                wallet: address(this),
                agent: agent,
                token: token,
                to: to,
                amount: amount,
                fee: fee,
                memo: memo,
                release: release
            })
        );
        // A hook may reach permissionless calls that freeze the wallet or retire the agent
        // (oracle freeze, matured recovery). Those win over anything checked before the hooks.
        if (frozen) return (Verdict.FREEZE, Reason.HOOK, 0, address(0));
        if (!_agentValid(agent)) return (Verdict.DENY, Reason.AGENT_INACTIVE, 0, address(0));
        if (uint8(hookVerdict) > uint8(verdict)) {
            verdict = hookVerdict;
            reason = Reason.HOOK;
        }
        // An escalated release can't be escalated again by a hook.
        if (release && verdict == Verdict.ESCALATE) {
            verdict = Verdict.DENY;
        }
        return (verdict, reason, fee, recipient);
    }

    /// @dev Rolls every window for this agent and token and checks `total` fits. Writes only
    ///      the window roll, never a spend.
    function _checkLimits(address agent, address token, uint256 total) private returns (Reason) {
        TokenConfig storage config = _tokens[token];
        AgentLimits storage limits = _agentLimits[agent][token];
        if (total > config.perTx || total > limits.perTx) return Reason.PER_TX_CAP;

        uint256 walletDay = _walletDay[token].roll(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        if (walletDay + total > config.daily) return Reason.WALLET_DAILY_CAP;
        uint256 walletMonth =
            _walletMonth[token].roll(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
        if (walletMonth + total > config.monthly) return Reason.WALLET_MONTHLY_CAP;

        uint256 agentDay =
            _agentDay[agent][token].roll(RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        if (agentDay + total > limits.daily) return Reason.AGENT_DAILY_CAP;
        uint256 agentMonth =
            _agentMonth[agent][token].roll(RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
        if (agentMonth + total > limits.monthly) return Reason.AGENT_MONTHLY_CAP;
        return Reason.NONE;
    }

    /// @dev Records a spend that `_checkLimits` already rolled and checked in this transaction.
    function _countSpend(address agent, address token, uint256 total) private {
        _walletDay[token].add(total, RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        _walletMonth[token].add(total, RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
        _agentDay[agent][token].add(total, RollingWindow.HOUR, RollingWindow.DAY_BUCKETS);
        _agentMonth[agent][token].add(total, RollingWindow.DAY, RollingWindow.MONTH_BUCKETS);
    }

    /// @dev Pays the fee, then counts and moves the payment and records volume. The fee goes
    ///      first so a balance that only covers the payment makes the payment fail instead of
    ///      skipping the fee. Returns the fee actually paid.
    function _settle(
        address agent,
        address token,
        address to,
        uint256 amount,
        address recipient,
        uint256 fee
    ) private returns (uint256 paidFee) {
        paidFee = _payFee(agent, token, recipient, fee);
        _countSpend(agent, token, amount);
        uint256 before = IERC20(token).balanceOf(address(this));
        // Every entry that reaches here (pay, payBatch, releaseEscalated) is nonReentrant, so
        // nothing can re-enter and change the balance mid-transfer except the token itself, and a
        // balance that moved by anything but `amount` only makes the payment revert.
        // slither-disable-next-line reentrancy-balance
        IERC20(token).safeTransfer(to, amount);
        if (before - IERC20(token).balanceOf(address(this)) != amount) revert UnsupportedToken();
        _recordVolume(token, amount);
    }

    /// @dev Pays the protocol fee if it can be paid. The fee leg never blocks the payment: the
    ///      transfer runs with a fixed gas stipend, its success flag and return data are ignored
    ///      (a revert, garbage, running out of gas or a missing return value all just mean "no
    ///      fee"), and so is a fee recipient that is this wallet. What counts is the balance that
    ///      actually left: it is counted against the limits and returned. Less than the quote is
    ///      fine; more than the quote is refused, because the limits were checked against the quote
    ///      and a token must not move more than it was asked to.
    function _payFee(address agent, address token, address recipient, uint256 fee)
        private
        returns (uint256 paid)
    {
        if (fee == 0 || recipient == address(this)) return 0;
        uint256 before = IERC20(token).balanceOf(address(this));
        bytes memory callData = abi.encodeCall(IERC20.transfer, (recipient, fee));
        assembly ("memory-safe") {
            pop(call(FEE_GAS, token, 0, add(callData, 0x20), mload(callData), 0, 0))
        }
        uint256 afterBalance = IERC20(token).balanceOf(address(this));
        if (afterBalance >= before) return 0;
        paid = before - afterBalance;
        if (paid > fee) revert UnsupportedToken();
        _countSpend(agent, token, paid);
    }

    function _recordVolume(address token, uint256 amount) private {
        try feeController.record(token, amount) { } catch { }
    }

    function _runHooks(PaymentContext memory context) private returns (Verdict strictest) {
        uint256 length = _hooks.length;
        for (uint256 i = 0; i < length; ++i) {
            Verdict verdict;
            try IPaymentHook(_hooks[i]).check{ gas: HOOK_GAS }(context) returns (Verdict v) {
                verdict = v;
            } catch {
                verdict = Verdict.DENY;
            }
            if (uint8(verdict) > uint8(strictest)) strictest = verdict;
        }
    }

    function _retireSignatures() private {
        emit SignaturesRetired(++signatureEpoch);
    }

    function _requireApproved(bytes32 kind, address target) private view {
        if (!_approved(kind, target)) revert NotApproved();
    }

    function _approved(bytes32 kind, address target) private view returns (bool) {
        return factory.isApproved(kind, target);
    }

    /// @dev One event per freeze: a wallet already frozen (for example by a hook that set off the
    ///      oracle) stays frozen without a second event naming a different source.
    function _freeze(FreezeSource source, Reason reason, bytes memory data) private {
        if (frozen) {
            // Only an owner or guardian freeze upgrades an oracle freeze. A POLICY freeze reaches
            // here only when a hook set off the oracle mid-payment: still the oracle's freeze.
            if (source == FreezeSource.OWNER || source == FreezeSource.GUARDIAN) {
                oracleFrozen = false;
            }
            return;
        }
        frozen = true;
        oracleFrozen = source == FreezeSource.ORACLE;
        emit WalletFrozen(source, reason, msg.sender, data);
    }

    function _requireAgent(address agent) private view {
        if (!_agentValid(agent)) revert NotAgent();
    }

    function _agentValid(address agent) private view returns (bool) {
        AgentConfig storage config = _agents[agent];
        return config.active && _agentEpochOf[agent] == agentEpoch
            && block.timestamp >= config.validAfter
            && (config.validUntil == 0 || block.timestamp <= config.validUntil);
    }

    function _requireOwnerAuth() private view {
        if (msg.sender != owner && msg.sender != address(this)) revert NotOwner();
    }

    function _requireDelayedAuth() private view {
        if (msg.sender == address(this)) return;
        if (msg.sender != owner) revert NotOwner();
        if (ownerDelay != 0) revert NotAuthorized();
    }

    /// @dev Zero means escalation is off, the loosest setting.
    function _escalationLooser(uint256 next, uint256 previous) private pure returns (bool) {
        if (previous == 0) return false;
        return next == 0 || next > previous;
    }

    function _actionId(uint256 nonce, bytes calldata data) private view returns (bytes32) {
        return keccak256(abi.encode(address(this), queueEpoch, nonce, data));
    }

    function _requireContract(address target) private view {
        if (target == address(0)) revert ZeroAddress();
        if (target.code.length == 0) revert NotContract();
    }

    function _bubble(bytes memory result) private pure {
        assembly ("memory-safe") {
            revert(add(result, 0x20), mload(result))
        }
    }
}
