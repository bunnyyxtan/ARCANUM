// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ISignatureAdapter } from "../interfaces/IArcanumProtocol.sol";

/// @notice Builds the EIP-712 digest of a Circle Gateway `BurnIntent` for a wallet to approve.
///         A burn intent moves USDC from the wallet's Gateway balance to a recipient on another
///         (or the same) domain; Gateway checks the wallet's ERC-1271 for this digest.
/// @dev Matches circlefin/evm-gateway-contracts (BurnIntentLib, TransferSpecLib, EIP712Domain):
///      domain {name: "GatewayWallet", version: "1"} with no chain id or verifying contract, so
///      the source contract, domain and token are pinned here instead. The wallet is always the
///      depositor and the signer, hook data is always empty, and the recipient must be an EVM
///      address so the wallet's vendor rules apply to it. The amount counted against the wallet's
///      limits is `value + maxFee`, the most the intent can take from the Gateway balance.
///      The destination is pinned too: the destination contract must be Circle's GatewayMinter
///      and the destination token must be USDC on a domain listed at deployment, so the checked
///      recipient is the one Gateway mints to. Supporting another domain means deploying a new
///      adapter and having the protocol timelock approve it.
contract GatewayBurnIntentAdapter is ISignatureAdapter {
    bytes32 public constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version)");
    bytes32 public constant TRANSFER_SPEC_TYPEHASH = keccak256(
        "TransferSpec(uint32 version,uint32 sourceDomain,uint32 destinationDomain,bytes32 sourceContract,bytes32 destinationContract,bytes32 sourceToken,bytes32 destinationToken,bytes32 sourceDepositor,bytes32 destinationRecipient,bytes32 sourceSigner,bytes32 destinationCaller,uint256 value,bytes32 salt,bytes hookData)"
    );
    bytes32 public constant BURN_INTENT_TYPEHASH = keccak256(
        "BurnIntent(uint256 maxBlockHeight,uint256 maxFee,TransferSpec spec)TransferSpec(uint32 version,uint32 sourceDomain,uint32 destinationDomain,bytes32 sourceContract,bytes32 destinationContract,bytes32 sourceToken,bytes32 destinationToken,bytes32 sourceDepositor,bytes32 destinationRecipient,bytes32 sourceSigner,bytes32 destinationCaller,uint256 value,bytes32 salt,bytes hookData)"
    );
    bytes32 public constant DOMAIN_SEPARATOR =
        keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, keccak256("GatewayWallet"), keccak256("1")));
    uint32 public constant TRANSFER_SPEC_VERSION = 1;
    /// @notice How far past the current block an intent may stay valid: 200,000 blocks. Arc made a
    ///         block every 0.507 s over the million blocks to 29 Nov 2026 (33,751,356 against
    ///         32,751,356), so that is about 28 hours. Without a bound, a signed intent could be
    ///         redeemed long after the rules it was approved under changed.
    uint256 public constant MAX_BLOCKS_AHEAD = 200_000;

    /// @notice The GatewayWallet contract on this chain.
    address public immutable gatewayWallet;
    /// @notice USDC on this chain, the only token Gateway burns from here.
    address public immutable usdc;
    /// @notice Gateway's domain id for this chain (26 for Arc).
    uint32 public immutable sourceDomain;
    /// @notice Circle's GatewayMinter, at the same address on every EVM domain of one network.
    address public immutable gatewayMinter;
    /// @notice USDC on each destination domain this adapter allows; zero means not allowed.
    mapping(uint32 domain => address token) public destinationToken;

    error InvalidParams();

    struct Intent {
        uint256 maxBlockHeight;
        uint256 maxFee;
        uint32 destinationDomain;
        bytes32 destinationContract;
        bytes32 destinationToken;
        bytes32 destinationRecipient;
        bytes32 destinationCaller;
        uint256 value;
        bytes32 salt;
        /// @dev Seconds-based expiry of the wallet's approval; at most one hour ahead.
        uint256 expiry;
    }

    /// @param domains Destination domains to allow, each with its USDC address in `tokens`.
    constructor(
        address gatewayWallet_,
        address gatewayMinter_,
        address usdc_,
        uint32 sourceDomain_,
        uint32[] memory domains,
        address[] memory tokens
    ) {
        if (gatewayWallet_.code.length == 0 || usdc_.code.length == 0) {
            revert InvalidParams();
        }
        if (gatewayMinter_ == address(0) || domains.length != tokens.length) {
            revert InvalidParams();
        }
        gatewayWallet = gatewayWallet_;
        gatewayMinter = gatewayMinter_;
        usdc = usdc_;
        sourceDomain = sourceDomain_;
        for (uint256 i = 0; i < domains.length; ++i) {
            if (tokens[i] == address(0)) revert InvalidParams();
            destinationToken[domains[i]] = tokens[i];
        }
    }

    /// @notice `params` = abi.encode(Intent).
    function build(address wallet, bytes calldata params)
        external
        view
        returns (Authorization memory authorization)
    {
        Intent memory intent = abi.decode(params, (Intent));
        if (
            intent.value == 0 || uint256(intent.destinationRecipient) >> 160 != 0
                || intent.maxBlockHeight > block.number + MAX_BLOCKS_AHEAD
        ) {
            revert InvalidParams();
        }
        address recipient = address(uint160(uint256(intent.destinationRecipient)));
        if (recipient == address(0)) revert InvalidParams();
        address token = destinationToken[intent.destinationDomain];
        if (
            token == address(0)
                || intent.destinationContract != bytes32(uint256(uint160(gatewayMinter)))
                || intent.destinationToken != bytes32(uint256(uint160(token)))
        ) revert InvalidParams();

        authorization = Authorization({
            hash: digest(wallet, intent),
            token: usdc,
            recipient: recipient,
            amount: intent.value + intent.maxFee,
            expiry: intent.expiry,
            // Gateway checks ERC-1271 offchain by simulation, from a caller it doesn't specify.
            // The digest itself pins Circle's GatewayWallet, the source domain and USDC.
            verifier: address(0)
        });
    }

    /// @notice The EIP-712 digest Gateway passes to the wallet's `isValidSignature`.
    function digest(address wallet, Intent memory intent) public view returns (bytes32) {
        bytes32 self = bytes32(uint256(uint160(wallet)));
        bytes32 specHash = keccak256(
            abi.encode(
                TRANSFER_SPEC_TYPEHASH,
                TRANSFER_SPEC_VERSION,
                sourceDomain,
                intent.destinationDomain,
                bytes32(uint256(uint160(gatewayWallet))),
                intent.destinationContract,
                bytes32(uint256(uint160(usdc))),
                intent.destinationToken,
                self,
                intent.destinationRecipient,
                self,
                intent.destinationCaller,
                intent.value,
                intent.salt,
                keccak256("")
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(BURN_INTENT_TYPEHASH, intent.maxBlockHeight, intent.maxFee, specHash)
        );
        return keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash));
    }

    /// @notice Circle's byte encoding of the same intent, as the Gateway API and
    ///         `GatewayWallet.getTypedDataHash` expect it.
    function encode(address wallet, Intent memory intent) external view returns (bytes memory) {
        bytes32 self = bytes32(uint256(uint160(wallet)));
        bytes memory spec = abi.encodePacked(
            bytes4(0xca85def7),
            TRANSFER_SPEC_VERSION,
            sourceDomain,
            intent.destinationDomain,
            bytes32(uint256(uint160(gatewayWallet))),
            intent.destinationContract,
            bytes32(uint256(uint160(usdc))),
            intent.destinationToken,
            self
        );
        spec = abi.encodePacked(
            spec,
            intent.destinationRecipient,
            self,
            intent.destinationCaller,
            intent.value,
            intent.salt,
            uint32(0)
        );
        return abi.encodePacked(
            bytes4(0x070afbc2), intent.maxBlockHeight, intent.maxFee, uint32(spec.length), spec
        );
    }
}
