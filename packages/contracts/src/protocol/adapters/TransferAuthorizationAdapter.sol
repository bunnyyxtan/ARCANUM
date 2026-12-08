// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ISignatureAdapter } from "../interfaces/IArcanumProtocol.sol";

interface IEIP3009Token {
    function DOMAIN_SEPARATOR() external view returns (bytes32);

    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
}

/// @notice Builds EIP-3009 authorization hashes (Circle FiatToken: USDC, EURC) for a wallet to
///         approve. `transferWithAuthorization` serves x402 payments; `receiveWithAuthorization`
///         serves deposits whose recipient pulls the funds, such as Circle Gateway.
/// @dev The wallet is always `from`, so a hash built here can only move the wallet's own tokens
///      to the stated recipient, for the stated value, before `validBefore`.
contract TransferAuthorizationAdapter is ISignatureAdapter {
    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    bytes32 public constant RECEIVE_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );

    error InvalidParams();

    /// @notice `params` = abi.encode(bool receive, address token, address to, uint256 value,
    ///         uint256 validAfter, uint256 validBefore, bytes32 nonce).
    function build(address wallet, bytes calldata params)
        external
        view
        returns (Authorization memory authorization)
    {
        (
            bool receiveMode,
            address token,
            address to,
            uint256 value,
            uint256 validAfter,
            uint256 validBefore,
            bytes32 nonce
        ) = abi.decode(params, (bool, address, address, uint256, uint256, uint256, bytes32));
        if (token.code.length == 0 || to == address(0) || to == wallet || value == 0) {
            revert InvalidParams();
        }
        if (validBefore <= validAfter) revert InvalidParams();

        bytes32 typehash = receiveMode
            ? RECEIVE_WITH_AUTHORIZATION_TYPEHASH
            : TRANSFER_WITH_AUTHORIZATION_TYPEHASH;
        bytes32 structHash =
            keccak256(abi.encode(typehash, wallet, to, value, validAfter, validBefore, nonce));
        authorization = Authorization({
            hash: keccak256(
                abi.encodePacked("\x19\x01", IEIP3009Token(token).DOMAIN_SEPARATOR(), structHash)
            ),
            token: token,
            recipient: to,
            amount: value,
            expiry: validBefore,
            // Only this token may redeem the hash: another contract with the same EIP-712 domain
            // must not reuse it.
            verifier: token
        });
    }
}
