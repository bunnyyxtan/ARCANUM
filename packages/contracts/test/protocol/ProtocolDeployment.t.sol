// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { AnomalyOracle } from "../../src/AnomalyOracle.sol";
import { IVendorRegistry } from "../../src/interfaces/IVendorRegistry.sol";
import { VendorRegistry } from "../../src/VendorRegistry.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { ArcanumFactory } from "../../src/protocol/ArcanumFactory.sol";
import { GatewayBurnIntentAdapter } from "../../src/protocol/adapters/GatewayBurnIntentAdapter.sol";
import {
    TransferAuthorizationAdapter
} from "../../src/protocol/adapters/TransferAuthorizationAdapter.sol";
import {
    AgentConfig,
    AgentLimits,
    IEscalationCouncil,
    IFeeController,
    IGuardianModule,
    TokenConfig
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { MockFiatToken } from "./ArcanumBase.sol";

/// The protocol exactly as scripts/deploy/deploy.html deploys it: FeeController and
/// ArcanumFactory owned by a 48h TimelockController from their constructors, the Safe as the
/// timelock's proposer and canceller, the oracle's owner, the fee manager and the fee treasury,
/// the rest ownerless. The deployer (`admin`) holds no role afterwards, and the oracle signer is
/// a dedicated key that is neither. Keep the constructor arguments in step with deploy.html.
contract ProtocolDeploymentTest is Test {
    uint256 internal constant DELAY = 48 hours;
    uint256 internal constant MAX_SCORE_AGE = 1 days;
    uint32 internal constant GATEWAY_DOMAIN = 26;
    address internal constant GATEWAY_MINTER = 0x2222222d7164433c4C09B0b0D809a9b52C04C205;
    bytes32 internal constant OP_SALT = keccak256("arcanum.fee.on");
    uint256 internal constant ONE = 1e6;

    address internal admin = 0xBd563E04E0290c3Ac1EFd8C57591085c45B88d57; // the deployer
    address internal safe = 0x4b93cEfa2A953628452Fbc36B9979516Ff96bf3f;
    address internal treasury = safe;
    address internal oracleSigner = 0x84b69e7e9Bf3FcE435043A4B991D15f3F6a779ef;
    address internal stranger = address(0xBAD);

    MockFiatToken internal usdc;
    address internal gatewayWallet;
    TimelockController internal timelock;
    VendorRegistry internal vendors;
    AnomalyOracle internal oracle;
    FeeController internal fees;
    EscalationCouncil internal escalations;
    GuardianModule internal guardians;
    TransferAuthorizationAdapter internal transferAdapter;
    GatewayBurnIntentAdapter internal gatewayAdapter;
    ArcanumFactory internal factory;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockFiatToken();
        gatewayWallet = address(new VendorRegistry()); // any contract stands in for Gateway

        address[] memory proposers = new address[](1);
        proposers[0] = safe;
        address[] memory executors = new address[](1);
        executors[0] = address(0);

        timelock = new TimelockController(DELAY, proposers, executors, address(0));
        vendors = new VendorRegistry();
        oracle = new AnomalyOracle(safe, oracleSigner, MAX_SCORE_AGE);
        fees = new FeeController(address(timelock), address(usdc), treasury, safe);
        escalations = new EscalationCouncil();
        guardians = new GuardianModule();
        transferAdapter = new TransferAuthorizationAdapter();
        uint32[] memory domains = new uint32[](1);
        domains[0] = GATEWAY_DOMAIN;
        address[] memory tokens = new address[](1);
        tokens[0] = address(usdc);
        gatewayAdapter = new GatewayBurnIntentAdapter(
            gatewayWallet, GATEWAY_MINTER, address(usdc), GATEWAY_DOMAIN, domains, tokens
        );
        address[] memory approved = new address[](2);
        approved[0] = address(transferAdapter);
        approved[1] = address(gatewayAdapter);
        factory = new ArcanumFactory(
            address(timelock),
            IFeeController(address(fees)),
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(escalations)),
                vendorRegistry: vendors,
                anomalyOracle: address(oracle),
                guardianModule: IGuardianModule(address(guardians))
            }),
            approved
        );
    }

    /// A governance change: turning the fee on at 0.1% above a 5,000 USDC monthly allowance.
    function _feeBatch()
        internal
        view
        returns (address[] memory targets, uint256[] memory values, bytes[] memory calls)
    {
        targets = new address[](1);
        values = new uint256[](1);
        calls = new bytes[](1);
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 10);
        targets[0] = address(fees);
        calls[0] =
            abi.encodeCall(FeeController.setTokenFee, (address(usdc), 5_000 * ONE, 2 * ONE, tiers));
    }

    function test_deployment_endState() public view {
        assertEq(timelock.getMinDelay(), DELAY);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), admin));
        assertFalse(timelock.hasRole(timelock.CANCELLER_ROLE(), admin));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), admin));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), safe));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(this)));

        assertEq(fees.owner(), address(timelock));
        assertEq(fees.pendingOwner(), address(0));
        assertEq(fees.usdc(), address(usdc));
        assertEq(fees.recipient(), treasury);
        assertEq(fees.feeManager(), safe);
        (uint256 fee,) = fees.quote(address(1), address(usdc), 1_000_000 * ONE);
        assertEq(fee, 0, "fee is off at launch");

        assertEq(factory.owner(), address(timelock));
        assertEq(factory.pendingOwner(), address(0));
        assertEq(address(factory.feeController()), address(fees));
        (IEscalationCouncil e,, address o, IGuardianModule g) = factory.defaults();
        assertEq(address(e), address(escalations));
        assertEq(o, address(oracle));
        assertEq(address(g), address(guardians));

        assertEq(oracle.owner(), safe);
        assertEq(oracle.pendingOwner(), address(0));
        assertEq(oracle.oracleSigner(), oracleSigner);
        assertTrue(oracleSigner != admin && oracleSigner != safe, "the signer is its own key");
        assertEq(oracle.maxScoreAge(), MAX_SCORE_AGE);

        assertEq(gatewayAdapter.gatewayWallet(), gatewayWallet);
        assertEq(gatewayAdapter.usdc(), address(usdc));
        assertEq(gatewayAdapter.sourceDomain(), GATEWAY_DOMAIN);
    }

    function test_deployment_noOneButTheTimelockChangesFeesOrFactory() public {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 5);
        (IEscalationCouncil e, IVendorRegistry v, address o, IGuardianModule g) = factory.defaults();
        address[2] memory callers = [admin, safe];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(
                abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, callers[i])
            );
            fees.setTokenFee(address(usdc), 10_000 * ONE, ONE, tiers);
            vm.prank(callers[i]);
            vm.expectRevert(
                abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, callers[i])
            );
            factory.setDefaults(ArcanumFactory.Defaults(e, v, o, g));
        }
    }

    function test_deployment_safeOwnsTheOracleAndTheSignerCannotBeTheSafe() public {
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, admin));
        oracle.setSigner(address(0x5160));

        vm.prank(oracleSigner);
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, oracleSigner)
        );
        oracle.setSigner(oracleSigner);

        vm.prank(safe);
        vm.expectRevert(AnomalyOracle.SignerIsOwner.selector);
        oracle.setSigner(safe);
        vm.prank(safe);
        oracle.setSigner(address(0x5160)); // the kill switch
        assertEq(oracle.oracleSigner(), address(0x5160));
    }

    function test_deployment_deployerCannotScheduleAndSafeCan() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory calls) = _feeBatch();
        vm.prank(admin);
        vm.expectRevert();
        timelock.scheduleBatch(targets, values, calls, bytes32(0), OP_SALT, DELAY);
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, calls, bytes32(0), OP_SALT, DELAY);
    }

    function test_deployment_feeChangesWaitTheFullDelay() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory calls) = _feeBatch();
        vm.prank(safe);
        timelock.scheduleBatch(targets, values, calls, bytes32(0), OP_SALT, DELAY);

        vm.warp(block.timestamp + DELAY - 1);
        vm.expectRevert();
        timelock.executeBatch(targets, values, calls, bytes32(0), OP_SALT);

        vm.warp(block.timestamp + 1);
        vm.prank(stranger);
        timelock.executeBatch(targets, values, calls, bytes32(0), OP_SALT);

        (uint256 freeAllowance, uint256 maxPerPayment, FeeController.Tier[] memory tiers) =
            fees.tokenFee(address(usdc));
        assertEq(freeAllowance, 5_000 * ONE);
        assertEq(maxPerPayment, 2 * ONE);
        assertEq(tiers[0].bps, 10);
    }

    function test_deployment_strangerCannotSchedule() public {
        (address[] memory targets, uint256[] memory values, bytes[] memory calls) = _feeBatch();
        vm.prank(stranger);
        vm.expectRevert();
        timelock.scheduleBatch(targets, values, calls, bytes32(0), OP_SALT, DELAY);
    }

    function test_deployment_walletsWorkOnTheNewSet() public {
        address owner = address(0x1001);
        address agent = address(0x2001);
        address vendor = address(0x4001);
        ArcanumWallet wallet = ArcanumWallet(factory.createWallet(owner, bytes32("first")));
        usdc.mint(address(wallet), 1_000 * ONE);

        vm.startPrank(owner);
        wallet.setToken(address(usdc), TokenConfig(true, 100 * ONE, 500 * ONE, 1_000 * ONE, 0));
        wallet.setAgent(agent, AgentConfig(true, 0, 0, type(uint256).max, false));
        wallet.setAgentLimits(agent, address(usdc), AgentLimits(100 * ONE, 500 * ONE, 1_000 * ONE));
        vm.stopPrank();

        vm.prank(agent);
        wallet.pay(address(usdc), vendor, 25 * ONE, bytes32("first payment"));
        assertEq(usdc.balanceOf(vendor), 25 * ONE);
        assertEq(usdc.balanceOf(treasury), 0);
    }
}
