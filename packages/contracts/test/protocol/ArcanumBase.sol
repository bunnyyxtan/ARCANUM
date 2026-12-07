// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { SignatureChecker } from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { VendorRegistry } from "../../src/VendorRegistry.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { ArcanumFactory } from "../../src/protocol/ArcanumFactory.sol";
import {
    TransferAuthorizationAdapter
} from "../../src/protocol/adapters/TransferAuthorizationAdapter.sol";
import {
    AgentConfig,
    AgentLimits,
    IEscalationCouncil,
    IFeeController,
    IGuardianModule,
    IPaymentHook,
    PaymentContext,
    TokenConfig,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";

/// @notice 6-decimal token with EIP-3009 transferWithAuthorization accepting ERC-1271 signers,
///         like Circle's FiatToken v2.2.
contract MockFiatToken is ERC20, EIP712 {
    bytes32 public constant TRANSFER_WITH_AUTHORIZATION_TYPEHASH = keccak256(
        "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
    );
    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    constructor() ERC20("Mock USDC", "USDC") EIP712("USDC", "2") { }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes memory signature
    ) external {
        require(block.timestamp > validAfter && block.timestamp < validBefore, "time");
        require(!authorizationState[from][nonce], "used");
        bytes32 digest = _hashTypedDataV4(
            keccak256(
                abi.encode(
                    TRANSFER_WITH_AUTHORIZATION_TYPEHASH,
                    from,
                    to,
                    value,
                    validAfter,
                    validBefore,
                    nonce
                )
            )
        );
        require(SignatureChecker.isValidSignatureNow(from, digest, signature), "sig");
        authorizationState[from][nonce] = true;
        _transfer(from, to, value);
    }
}

/// @notice Takes an extra 1% from the sender on every transfer: the wallet must refuse it,
///         because its balance would drop by more than it agreed to pay.
contract FeeOnTransferToken is ERC20 {
    constructor() ERC20("Taxed", "TAX") { }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            uint256 tax = value / 100;
            super._update(from, address(0xdead), tax);
            super._update(from, to, value);
        } else {
            super._update(from, to, value);
        }
    }
}

contract StaticHook is IPaymentHook {
    Verdict public verdict;
    bool public shouldRevert;
    uint256 public calls;

    function set(Verdict v, bool r) external {
        verdict = v;
        shouldRevert = r;
    }

    function check(PaymentContext calldata) external returns (Verdict) {
        ++calls;
        if (shouldRevert) revert("hook");
        return verdict;
    }
}

abstract contract ArcanumBase is Test {
    uint256 internal constant USDC = 1e6;

    MockFiatToken internal usdc;
    VendorRegistry internal vendors;
    AnomalyOracle internal oracle;
    FeeController internal fees;
    EscalationCouncil internal escalations;
    GuardianModule internal guardianModule;
    ArcanumFactory internal factory;
    TransferAuthorizationAdapter internal adapter;
    ArcanumWallet internal wallet;

    address internal timelock = address(0x71AE);
    address internal treasury = address(0x7EA5);
    address internal feeManager = address(0xFEE);
    address internal owner = address(0x1001);
    address internal agent = address(0x2001);
    address internal agentTwo = address(0x2002);
    address internal vendor = address(0x4001);
    address internal stranger = address(0xBAD);
    address internal guardianA = address(0x6001);
    address internal guardianB = address(0x6002);
    address internal guardianC = address(0x6003);
    address internal councilA = address(0x3001);
    address internal councilB = address(0x3002);
    uint256 internal oracleKey = 0xA11CE;

    function setUpProtocol() internal {
        vm.warp(1_800_000_000);
        usdc = new MockFiatToken();
        vendors = new VendorRegistry();
        oracle = new AnomalyOracle(timelock, vm.addr(oracleKey), 1 days);
        fees = new FeeController(timelock, address(usdc), treasury, feeManager);
        escalations = new EscalationCouncil();
        guardianModule = new GuardianModule();
        adapter = new TransferAuthorizationAdapter();
        address[] memory approved = new address[](1);
        approved[0] = address(adapter);
        factory = new ArcanumFactory(
            timelock,
            IFeeController(address(fees)),
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(escalations)),
                vendorRegistry: vendors,
                anomalyOracle: address(oracle),
                guardianModule: IGuardianModule(address(guardianModule))
            }),
            approved
        );
        wallet = ArcanumWallet(factory.createWallet(owner, bytes32("main")));
        usdc.mint(address(wallet), 10_000 * USDC);
    }

    /// USDC enabled: 500 per tx, 1,000 a day, 5,000 a month, escalation above 100.
    /// Agent: 300 per tx, 600 a day, 3,000 a month, all categories.
    function setUpWallet() internal {
        vm.startPrank(owner);
        wallet.setToken(
            address(usdc),
            TokenConfig({
                enabled: true,
                perTx: 500 * USDC,
                daily: 1_000 * USDC,
                monthly: 5_000 * USDC,
                escalationAbove: 100 * USDC
            })
        );
        _addAgent(agent);
        address[] memory council = new address[](2);
        council[0] = councilA;
        council[1] = councilB;
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (council, 2, 1 days))
        );
        vm.stopPrank();
    }

    /// Owner configures guardians through ownerCall (caller must be pranked as owner).
    function _configureGuardians(address[] memory list, uint256 threshold, uint256 delay) internal {
        wallet.ownerCall(
            address(guardianModule),
            abi.encodeCall(GuardianModule.configure, (list, threshold, delay))
        );
    }

    /// Owner allowlists a vendor through ownerCall (caller must be pranked as owner).
    function _addVendor(address who, uint8 category, uint256 cap) internal {
        wallet.ownerCall(
            address(vendors),
            abi.encodeCall(VendorRegistry.addVendor, (who, category, cap, bytes32("v")))
        );
    }

    function _addAgent(address who) internal {
        wallet.setAgent(
            who,
            AgentConfig({
                active: true,
                validAfter: 0,
                validUntil: 0,
                categories: type(uint256).max,
                allowlistOnly: false
            })
        );
        wallet.setAgentLimits(
            who,
            address(usdc),
            AgentLimits({ perTx: 300 * USDC, daily: 600 * USDC, monthly: 3_000 * USDC })
        );
    }

    function _guardians() internal view returns (address[] memory list) {
        list = new address[](3);
        list[0] = guardianA;
        list[1] = guardianB;
        list[2] = guardianC;
    }

    /// ERC-1271 check as USDC itself makes it when redeeming an EIP-3009 authorization.
    function _sigCheck(bytes32 hash) internal returns (bytes4) {
        vm.prank(address(usdc));
        return wallet.isValidSignature(hash, "");
    }

    function _pay(address who, uint256 amount) internal returns (Verdict verdict, bytes32 id) {
        vm.prank(who);
        return wallet.pay(address(usdc), vendor, amount, bytes32("memo"));
    }
}
