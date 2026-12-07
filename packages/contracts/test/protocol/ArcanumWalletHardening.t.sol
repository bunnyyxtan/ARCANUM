// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../src/protocol/GuardianModule.sol";
import { ArcanumFactory } from "../../src/protocol/ArcanumFactory.sol";
import {
    AgentConfig,
    AgentLimits,
    IEscalationCouncil,
    IFeeController,
    IGuardianModule,
    Reason,
    TokenConfig
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice A fee controller that tries to take everything and reverts on record.
contract GreedyFeeController {
    address public immutable usdc;
    address public immutable taker;

    constructor(address usdc_, address taker_) {
        usdc = usdc_;
        taker = taker_;
    }

    function quote(address, address, uint256 amount) external view returns (uint256, address) {
        return (amount, taker);
    }

    function record(address, uint256) external pure {
        revert("no");
    }
}

/// @notice Regression tests for the issues found in review: each one fails on the earlier code.
contract ArcanumWalletHardeningTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
        vm.prank(owner);
        wallet.setAdapter(address(adapter), true);
    }

    function _params(uint256 value, uint256 validBefore, bytes32 nonce)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(false, address(usdc), vendor, value, 0, validBefore, nonce);
    }

    function _approve(uint256 value, bytes32 nonce) internal returns (bytes32) {
        vm.prank(agent);
        return wallet.approveSignature(
            address(adapter), _params(value, block.timestamp + 30 minutes, nonce)
        );
    }

    // 1. A long-lived signature could be spent in a later window than it was counted in.
    function test_signatureLifetimeIsCappedAtOneHour() public {
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.SignatureExpiryInvalid.selector);
        wallet.approveSignature(
            address(adapter), _params(10 * USDC, block.timestamp + 1 hours + 1, bytes32("x"))
        );
    }

    // 2. Tightening must kill signatures already approved.
    function test_signatureDiesWhenAdapterUninstalled() public {
        bytes32 hash = _approve(10 * USDC, bytes32("a"));
        vm.prank(owner);
        wallet.setAdapter(address(adapter), false);
        assertEq(_sigCheck(hash), bytes4(0xffffffff));
    }

    function test_signatureDiesWhenTokenDisabled() public {
        bytes32 hash = _approve(10 * USDC, bytes32("b"));
        vm.prank(owner);
        wallet.setToken(
            address(usdc),
            TokenConfig({ enabled: false, perTx: 0, daily: 0, monthly: 0, escalationAbove: 0 })
        );
        assertEq(_sigCheck(hash), bytes4(0xffffffff));
    }

    function test_signatureDiesWhenRecipientBlocked() public {
        bytes32 hash = _approve(10 * USDC, bytes32("c"));
        vm.prank(owner);
        wallet.blockVendor(vendor);
        assertEq(_sigCheck(hash), bytes4(0xffffffff));
    }

    function test_revokeAllSignatures() public {
        bytes32 first = _approve(10 * USDC, bytes32("d"));
        bytes32 second = _approve(10 * USDC, bytes32("e"));
        vm.prank(owner);
        wallet.revokeAllSignatures();
        assertEq(_sigCheck(first), bytes4(0xffffffff));
        assertEq(_sigCheck(second), bytes4(0xffffffff));
    }

    // 3. A recovery voted by a guardian set the owner replaced must not execute.
    function test_replacedGuardiansCannotFinishRecovery() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        vm.stopPrank();
        vm.prank(guardianA);
        guardianModule.voteRecovery(address(wallet), stranger);
        vm.prank(guardianB);
        guardianModule.voteRecovery(address(wallet), stranger);

        vm.startPrank(owner);
        _configureGuardians(new address[](0), 0, 0);
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(GuardianModule.NoRecovery.selector);
        guardianModule.executeRecovery(address(wallet));
        assertEq(wallet.owner(), owner);
    }

    // 4. A zero USDC instant allowance is an owner option: with the delay on, every withdrawal
    //    then goes through the scheduled (vetoable) path.
    function test_zeroUsdcInstantAllowanceIsAllowedUnderADelay() public {
        vm.startPrank(owner);
        wallet.setOwnerDelay(1 days);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(address(usdc), owner, 1);
        vm.stopPrank();

        vm.startPrank(address(wallet)); // a matured queue action raises it, then lowering is direct
        wallet.setInstantAllowance(address(usdc), 50 * USDC);
        vm.stopPrank();
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 0);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(address(usdc), owner, 1);

        bytes memory data = abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), owner, 7 * USDC));
        wallet.schedule(data);
        vm.stopPrank();
        vm.warp(block.timestamp + 1 days);
        wallet.execute(1, data);
        assertEq(usdc.balanceOf(owner), 7 * USDC);
    }

    // 7. A faulty fee controller can neither take more than 0.3% nor block payments.
    function test_walletCapsFeeAndSurvivesFaultyController() public {
        GreedyFeeController greedy = new GreedyFeeController(address(usdc), treasury);
        ArcanumFactory greedyFactory = new ArcanumFactory(
            timelock,
            IFeeController(address(greedy)),
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(escalations)),
                vendorRegistry: vendors,
                anomalyOracle: address(oracle),
                guardianModule: IGuardianModule(address(guardianModule))
            }),
            new address[](0)
        );
        ArcanumWallet exposed = ArcanumWallet(greedyFactory.createWallet(owner, bytes32("greedy")));
        usdc.mint(address(exposed), 1_000 * USDC);
        vm.startPrank(owner);
        exposed.setToken(
            address(usdc),
            TokenConfig({
                enabled: true,
                perTx: 500 * USDC,
                daily: 500 * USDC,
                monthly: 500 * USDC,
                escalationAbove: 0
            })
        );
        (AgentConfig memory config,) = wallet.agentConfig(agent);
        exposed.setAgent(agent, config);
        exposed.setAgentLimits(
            agent, address(usdc), AgentLimits(500 * USDC, 500 * USDC, 500 * USDC)
        );
        vm.stopPrank();

        vm.prank(agent);
        exposed.pay(address(usdc), vendor, 100 * USDC, bytes32(0));
        assertEq(usdc.balanceOf(vendor), 100 * USDC);
        assertEq(usdc.balanceOf(treasury), 300_000, "0.3% of 100 USDC at most");
    }
}
