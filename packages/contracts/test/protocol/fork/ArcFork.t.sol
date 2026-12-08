// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { AnomalyOracle } from "../../../src/AnomalyOracle.sol";
import { VendorRegistry } from "../../../src/VendorRegistry.sol";
import { ArcanumWallet } from "../../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../../src/protocol/GuardianModule.sol";
import { ArcanumFactory } from "../../../src/protocol/ArcanumFactory.sol";
import {
    TransferAuthorizationAdapter
} from "../../../src/protocol/adapters/TransferAuthorizationAdapter.sol";
import {
    GatewayBurnIntentAdapter
} from "../../../src/protocol/adapters/GatewayBurnIntentAdapter.sol";
import {
    AgentConfig,
    AgentLimits,
    IEscalationCouncil,
    IFeeController,
    IGuardianModule,
    TokenConfig
} from "../../../src/protocol/interfaces/IArcanumProtocol.sol";

interface IFiatToken3009 {
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes memory signature
    ) external;
}

interface IGatewayWallet {
    function domainSeparator() external view returns (bytes32);
    function getTypedDataHash(bytes calldata intent) external view returns (bytes32);
    function domain() external view returns (uint32);
}

/// @notice Runs the wallet against Arc's real USDC with Arc execution semantics.
///         Run with Arc Foundry: ARC_FORK=true FOUNDRY_PROFILE=arc arc-forge test
///         --match-contract ArcForkTest --fork-url <Arc RPC>. Skipped otherwise.
contract ArcForkTest is Test {
    IERC20 internal constant USDC = IERC20(0x3600000000000000000000000000000000000000);
    uint256 internal constant ONE = 1e6;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal vendor = makeAddr("vendor");
    address internal treasury = makeAddr("treasury");
    address internal council = makeAddr("council");

    ArcanumWallet internal wallet;
    FeeController internal fees;
    TransferAuthorizationAdapter internal adapter;
    ArcanumFactory internal factory;
    bool internal enabled;

    function setUp() public {
        enabled = vm.envOr("ARC_FORK", false);
        if (!enabled) return;

        VendorRegistry vendors = new VendorRegistry();
        AnomalyOracle oracle = new AnomalyOracle(address(this), makeAddr("signer"), 1 days);
        fees = new FeeController(address(this), address(USDC), treasury, address(this));
        EscalationCouncil escalations = new EscalationCouncil();
        GuardianModule guardianModule = new GuardianModule();
        adapter = new TransferAuthorizationAdapter();
        address[] memory approved = new address[](1);
        approved[0] = address(adapter);
        factory = new ArcanumFactory(
            address(this),
            IFeeController(address(fees)),
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(escalations)),
                vendorRegistry: vendors,
                anomalyOracle: address(oracle),
                guardianModule: IGuardianModule(address(guardianModule))
            }),
            approved
        );
        wallet = ArcanumWallet(factory.createWallet(owner, bytes32("fork")));

        // Native USDC has 18 decimals; the ERC-20 view at 0x3600 shows the same balance in 6.
        vm.deal(address(wallet), 1_000 ether);

        vm.startPrank(owner);
        wallet.setToken(
            address(USDC), TokenConfig(true, 200 * ONE, 500 * ONE, 1_000 * ONE, 150 * ONE)
        );
        wallet.setAgent(agent, AgentConfig(true, 0, 0, type(uint256).max, false));
        wallet.setAgentLimits(agent, address(USDC), AgentLimits(200 * ONE, 500 * ONE, 1_000 * ONE));
        wallet.setAdapter(address(adapter), true);
        address[] memory members = new address[](1);
        members[0] = council;
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (members, 1, 1 days))
        );
        vm.stopPrank();
    }

    function test_fork_nativeBalanceShowsThroughErc20() public view {
        if (!enabled) return;
        assertEq(USDC.balanceOf(address(wallet)), 1_000 * ONE);
    }

    function test_fork_agentPaysRealUsdcWithFee() public {
        if (!enabled) return;
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 5);
        fees.setTokenFee(address(USDC), 0, 0, tiers);

        vm.prank(agent);
        wallet.pay(address(USDC), vendor, 100 * ONE, bytes32("fork"));
        assertEq(USDC.balanceOf(vendor), 100 * ONE);
        assertEq(USDC.balanceOf(treasury), 50_000);
        assertEq(USDC.balanceOf(address(wallet)), 1_000 * ONE - 100 * ONE - 50_000);
    }

    function test_fork_realUsdcAcceptsWalletSignature() public {
        if (!enabled) return;
        uint256 validBefore = block.timestamp + 30 minutes;
        bytes32 nonce = keccak256("fork-nonce");
        bytes memory params =
            abi.encode(false, address(USDC), vendor, 25 * ONE, uint256(0), validBefore, nonce);
        vm.prank(agent);
        wallet.approveSignature(address(adapter), params);

        vm.prank(vendor);
        IFiatToken3009(address(USDC))
            .transferWithAuthorization(address(wallet), vendor, 25 * ONE, 0, validBefore, nonce, "");
        assertEq(USDC.balanceOf(vendor), 25 * ONE);
    }

    function test_fork_unapprovedSignatureIsRejectedByRealUsdc() public {
        if (!enabled) return;
        uint256 validBefore = block.timestamp + 30 minutes;
        vm.prank(vendor);
        vm.expectRevert();
        IFiatToken3009(address(USDC))
            .transferWithAuthorization(
                address(wallet), vendor, 25 * ONE, 0, validBefore, keccak256("never"), ""
            );
    }

    function test_fork_plainNativeSendIsRefused() public {
        if (!enabled) return;
        vm.deal(vendor, 1 ether);
        vm.prank(vendor);
        (bool ok,) = address(wallet).call{ value: 1 ether }("");
        assertFalse(ok);
    }

    function test_fork_ownerWithdrawsRealUsdc() public {
        if (!enabled) return;
        vm.prank(owner);
        wallet.withdraw(address(USDC), owner, 400 * ONE);
        assertEq(USDC.balanceOf(owner), 400 * ONE);
    }

    function _gatewayWallet() internal view returns (address) {
        if (block.chainid == 5042) return 0x77777777Dcc4d5A8B6E418Fd04D8997ef11000eE;
        revert("unknown Arc chain");
    }

    /// The digest the wallet approves is the one Circle's deployed GatewayWallet checks.
    function test_fork_gatewayDigestMatchesCircle() public {
        if (!enabled) return;
        IGatewayWallet gw = IGatewayWallet(_gatewayWallet());
        uint32[] memory domains = new uint32[](1);
        domains[0] = 6;
        address[] memory tokens = new address[](1);
        tokens[0] = address(0xC1);
        GatewayBurnIntentAdapter gateway = new GatewayBurnIntentAdapter(
            address(gw), address(0xC0), address(USDC), gw.domain(), domains, tokens
        );
        factory.setApproved(factory.SIGNATURE_ADAPTER(), address(gateway), true);
        assertEq(gateway.DOMAIN_SEPARATOR(), gw.domainSeparator());

        GatewayBurnIntentAdapter.Intent memory intent = GatewayBurnIntentAdapter.Intent({
            maxBlockHeight: block.number + 1_000,
            maxFee: 2 * ONE,
            destinationDomain: 6,
            destinationContract: bytes32(uint256(0xC0)),
            destinationToken: bytes32(uint256(0xC1)),
            destinationRecipient: bytes32(uint256(uint160(vendor))),
            destinationCaller: bytes32(0),
            value: 40 * ONE,
            salt: keccak256("fork-salt"),
            expiry: block.timestamp + 30 minutes
        });
        bytes32 structHash = gw.getTypedDataHash(gateway.encode(address(wallet), intent));
        bytes32 expected = keccak256(abi.encodePacked(hex"1901", gw.domainSeparator(), structHash));
        assertEq(gateway.digest(address(wallet), intent), expected);

        vm.prank(owner);
        wallet.setAdapter(address(gateway), true);
        vm.prank(agent);
        bytes32 hash = wallet.approveSignature(address(gateway), abi.encode(intent));
        assertEq(hash, expected);
        assertEq(wallet.isValidSignature(expected, ""), bytes4(0x1626ba7e));
    }
}
