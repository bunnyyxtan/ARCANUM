// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts/access/Ownable2Step.sol";
import { SSTORE2 } from "@solady/utils/SSTORE2.sol";

import { IVendorRegistry } from "../interfaces/IVendorRegistry.sol";
import { ArcanumWallet } from "./ArcanumWallet.sol";
import {
    IEscalationCouncil,
    IFeeController,
    IGuardianModule
} from "./interfaces/IArcanumProtocol.sol";

/// @notice Deploys complete, standalone ArcanumWallets with CREATE2. Anyone may create a wallet.
/// @dev The wallet's creation code is written once to two data contracts (SSTORE2), since it is
///      larger than one contract may be, so the factory stays far below the contract size limit. Owned by the protocol timelock, which can change
///      the module defaults handed to wallets created from then on, and the list of approved
///      adapters and modules. Wallets install only approved adapters and modules, and an adapter
///      that loses its approval stops working in every wallet at once. Existing wallets keep their
///      modules until their own owner rotates them.
contract ArcanumFactory is Ownable2Step {
    struct Defaults {
        IEscalationCouncil escalationManager;
        IVendorRegistry vendorRegistry;
        address anomalyOracle;
        IGuardianModule guardianModule;
    }

    error ZeroAddress();
    error NotContract();
    error ApprovalWithdrawn();
    error DefaultWithdrawn();

    event WalletCreated(
        address indexed wallet,
        address indexed owner,
        address indexed creator,
        uint256 defaultsVersion
    );
    event DefaultsUpdated(
        uint256 version,
        address escalationManager,
        address vendorRegistry,
        address anomalyOracle,
        address guardianModule
    );
    event ApprovalSet(bytes32 indexed kind, address indexed target, bool approved);

    /// @notice Approval roles, the same keys the wallet uses.
    bytes32 public constant ESCALATION_MANAGER = keccak256("ARCANUM_ESCALATION_MANAGER");
    bytes32 public constant VENDOR_REGISTRY = keccak256("ARCANUM_VENDOR_REGISTRY");
    bytes32 public constant ANOMALY_ORACLE = keccak256("ARCANUM_ANOMALY_ORACLE");
    bytes32 public constant GUARDIAN_MODULE = keccak256("ARCANUM_GUARDIAN_MODULE");
    bytes32 public constant SIGNATURE_ADAPTER = keccak256("ARCANUM_SIGNATURE_ADAPTER");

    IFeeController public immutable feeController;
    /// @notice Data contracts holding the first and second half of the wallet creation code.
    address public immutable walletCode;
    address public immutable walletCodeTail;
    /// @notice keccak256 of the wallet creation code, for verification.
    bytes32 public immutable walletCodeHash;

    Defaults public defaults;
    uint256 public defaultsVersion;
    /// @notice Adapters and modules wallets may install, per role. Every default is approved for
    ///         its role when it is set.
    mapping(bytes32 kind => mapping(address target => bool)) public isApproved;
    /// @notice Set once an approval is withdrawn. A withdrawn adapter or module can never be
    ///         approved again for that role, so withdrawing is a permanent kill switch and can't
    ///         bring back signatures or wallets that relied on it.
    mapping(bytes32 kind => mapping(address target => bool)) public wasWithdrawn;

    /// @param adapters Signature adapters to approve from the start.
    constructor(
        address owner_,
        IFeeController feeController_,
        Defaults memory initialDefaults,
        address[] memory adapters
    ) Ownable(owner_) {
        _requireContract(address(feeController_));
        feeController = feeController_;
        bytes memory code = type(ArcanumWallet).creationCode;
        uint256 half = code.length / 2;
        walletCode = SSTORE2.write(_slice(code, 0, half));
        walletCodeTail = SSTORE2.write(_slice(code, half, code.length));
        walletCodeHash = keccak256(code);
        _setDefaults(initialDefaults);
        for (uint256 i = 0; i < adapters.length; ++i) {
            _setApproved(SIGNATURE_ADAPTER, adapters[i], true);
        }
    }

    /// @notice Creates a wallet for `owner`. The address depends on the caller, the owner and
    ///         `salt`, so nobody can take another creator's address, and it does not change when
    ///         the defaults do: the wallet reads its modules from this factory while it is built.
    function createWallet(address owner, bytes32 salt) external returns (address wallet) {
        if (owner == address(0)) revert ZeroAddress();
        _requireDefaultsApproved();
        bytes memory initCode = _initCode(owner);
        bytes32 fullSalt = keccak256(abi.encode(msg.sender, owner, salt));
        assembly ("memory-safe") {
            wallet := create2(0, add(initCode, 0x20), mload(initCode), fullSalt)
        }
        if (wallet == address(0)) revert NotContract();
        emit WalletCreated(wallet, owner, msg.sender, defaultsVersion);
    }

    /// @notice The address `createWallet` returns for these inputs.
    function predictWallet(address creator, address owner, bytes32 salt)
        external
        view
        returns (address)
    {
        bytes32 fullSalt = keccak256(abi.encode(creator, owner, salt));
        bytes32 hash = keccak256(
            abi.encodePacked(bytes1(0xff), address(this), fullSalt, keccak256(_initCode(owner)))
        );
        return address(uint160(uint256(hash)));
    }

    /// @notice Sets the modules handed to new wallets. Each one becomes approved.
    function setDefaults(Defaults calldata nextDefaults) external onlyOwner {
        _setDefaults(nextDefaults);
    }

    /// @notice Approves or withdraws an adapter or module for one role. Withdrawing an adapter invalidates
    ///         every signature built with it and stops new ones; a withdrawn module stays in
    ///         wallets that already use it until they rotate, but no wallet can rotate to it,
    ///         and while it is a default no new wallet can be created.
    function setApproved(bytes32 kind, address target, bool approved) external onlyOwner {
        _setApproved(kind, target, approved);
    }

    function _initCode(address owner) private view returns (bytes memory) {
        return abi.encodePacked(
            SSTORE2.read(walletCode), SSTORE2.read(walletCodeTail), abi.encode(owner)
        );
    }

    function _slice(bytes memory data, uint256 start, uint256 end)
        private
        pure
        returns (bytes memory part)
    {
        uint256 length = end - start;
        part = new bytes(length);
        // Copies whole words; `new bytes` pads to a full word, so the last one stays inside `part`.
        assembly ("memory-safe") {
            let src := add(add(data, 0x20), start)
            let dst := add(part, 0x20)
            for { let i := 0 } lt(i, length) { i := add(i, 0x20) } {
                mstore(add(dst, i), mload(add(src, i)))
            }
        }
    }

    function _setApproved(bytes32 kind, address target, bool approved) private {
        if (approved) {
            _requireContract(target);
            if (wasWithdrawn[kind][target]) revert ApprovalWithdrawn();
        } else if (isApproved[kind][target]) {
            wasWithdrawn[kind][target] = true;
        }
        isApproved[kind][target] = approved;
        emit ApprovalSet(kind, target, approved);
    }

    /// @dev A withdrawn default stops wallet creation until the timelock sets a replacement.
    function _requireDefaultsApproved() private view {
        Defaults memory current = defaults;
        if (
            !isApproved[ESCALATION_MANAGER][address(current.escalationManager)]
                || !isApproved[VENDOR_REGISTRY][address(current.vendorRegistry)]
                || !isApproved[ANOMALY_ORACLE][current.anomalyOracle]
                || !isApproved[GUARDIAN_MODULE][address(current.guardianModule)]
        ) revert DefaultWithdrawn();
    }

    function _setDefaults(Defaults memory next) private {
        _setApproved(ESCALATION_MANAGER, address(next.escalationManager), true);
        _setApproved(VENDOR_REGISTRY, address(next.vendorRegistry), true);
        _setApproved(ANOMALY_ORACLE, next.anomalyOracle, true);
        _setApproved(GUARDIAN_MODULE, address(next.guardianModule), true);
        defaults = next;
        uint256 version = ++defaultsVersion;
        emit DefaultsUpdated(
            version,
            address(next.escalationManager),
            address(next.vendorRegistry),
            next.anomalyOracle,
            address(next.guardianModule)
        );
    }

    function _requireContract(address target) private view {
        if (target == address(0)) revert ZeroAddress();
        if (target.code.length == 0) revert NotContract();
    }
}
