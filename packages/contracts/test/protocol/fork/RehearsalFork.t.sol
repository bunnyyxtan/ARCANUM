// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";
import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { AnomalyOracle } from "../../../src/AnomalyOracle.sol";
import { ArcanumFactory } from "../../../src/protocol/ArcanumFactory.sol";
import { ArcanumWallet } from "../../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../../src/protocol/EscalationCouncil.sol";
import { GuardianModule } from "../../../src/protocol/GuardianModule.sol";
import {
    AgentConfig,
    AgentLimits,
    Reason,
    TokenConfig,
    Verdict
} from "../../../src/protocol/interfaces/IArcanumProtocol.sol";

interface IUsdc {
    function balanceOf(address) external view returns (uint256);
}

/// @notice Wallet lifecycle against the nine contracts as deployed by scripts/deploy/deploy.html on
///         a fork of Arc Mainnet, with Arc's real USDC. Point it at the rehearsal node:
///         `ARC_REHEARSAL=true FACTORY=0x.. ORACLE=0x.. COUNCIL=0x.. GUARDIANS=0x.. SAFE=0x..
///         forge test --match-contract RehearsalFork --fork-url http://127.0.0.1:8545`.
///         Skipped otherwise. Test keys only.
contract RehearsalForkTest is Test {
    IUsdc internal constant USDC = IUsdc(0x3600000000000000000000000000000000000000);
    uint256 internal constant ONE = 1e6;
    uint256 internal constant RECOVERY = 3 days;
    uint256 internal constant DELAY = 4 days;

    bool internal enabled;
    ArcanumFactory internal factory;
    AnomalyOracle internal oracle;
    EscalationCouncil internal council;
    GuardianModule internal guardians;
    address internal safe;
    ArcanumWallet internal wallet;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal vendor = makeAddr("vendor");
    address internal sink = makeAddr("sink");
    address internal cA = makeAddr("councilA");
    address internal cB = makeAddr("councilB");
    address internal g1 = makeAddr("g1");
    address internal g2 = makeAddr("g2");
    address internal g3 = makeAddr("g3");
    uint256 internal signerKey = 0x51617;

    modifier onlyRehearsal() {
        if (!enabled) return;
        _;
    }

    function setUp() public {
        enabled = vm.envOr("ARC_REHEARSAL", false);
        if (!enabled) return;
        factory = ArcanumFactory(vm.envAddress("FACTORY"));
        oracle = AnomalyOracle(vm.envAddress("ORACLE"));
        council = EscalationCouncil(vm.envAddress("COUNCIL"));
        guardians = GuardianModule(vm.envAddress("GUARDIANS"));
        safe = vm.envAddress("SAFE");
        wallet = _newWallet(bytes32("main"));
        _fund(wallet);
        vm.startPrank(owner);
        _config(wallet);
        address[] memory members = new address[](2);
        members[0] = cA;
        members[1] = cB;
        wallet.ownerCall(
            address(council),
            abi.encodeCall(EscalationCouncil.configureWallet, (members, 2, 1 days))
        );
        vm.stopPrank();
    }

    function _newWallet(bytes32 salt) internal returns (ArcanumWallet w) {
        vm.prank(owner);
        w = ArcanumWallet(payable(factory.createWallet(owner, salt)));
    }

    function _fund(ArcanumWallet w) internal {
        vm.deal(address(w), 1_000 ether); // native USDC: 18 decimals, 6 on the ERC-20 view
    }

    /// 200 per tx, 500 a day, 1,000 a month; escalation above 150. Agent: same caps.
    function _config(ArcanumWallet w) internal {
        w.setToken(address(USDC), TokenConfig(true, 200 * ONE, 500 * ONE, 1_000 * ONE, 150 * ONE));
        w.setAgent(agent, AgentConfig(true, 0, 0, type(uint256).max, false));
        w.setAgentLimits(agent, address(USDC), AgentLimits(200 * ONE, 500 * ONE, 1_000 * ONE));
    }

    function _guardianList() internal view returns (address[] memory gs) {
        gs = new address[](3);
        gs[0] = g1;
        gs[1] = g2;
        gs[2] = g3;
    }

    /// Guardians first, then the allowance, then the delay: the order the app uses.
    function _protect(ArcanumWallet w, uint256 allowance) internal {
        vm.startPrank(owner);
        w.ownerCall(
            address(guardians),
            abi.encodeCall(GuardianModule.configure, (_guardianList(), 2, RECOVERY))
        );
        if (allowance != 0) w.setInstantAllowance(address(USDC), allowance);
        w.setOwnerDelay(DELAY);
        vm.stopPrank();
    }

    function _denied(Reason r) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ArcanumWallet.PaymentDenied.selector, r);
    }

    // ------------------------------------------------ payments

    function test_agentPaysInsideLimits_andLimitsHold() public onlyRehearsal {
        vm.startPrank(agent);
        for (uint256 i = 0; i < 5; ++i) {
            (Verdict v,) = wallet.pay(address(USDC), vendor, 100 * ONE, bytes32("p"));
            assertTrue(v == Verdict.ALLOW);
        }
        assertEq(USDC.balanceOf(vendor), 500 * ONE);
        vm.expectRevert(_denied(Reason.WALLET_DAILY_CAP)); // wallet cap is hit before the agent cap
        wallet.pay(address(USDC), vendor, 100 * ONE, bytes32("p"));
        vm.expectRevert(_denied(Reason.PER_TX_CAP));
        wallet.pay(address(USDC), vendor, 201 * ONE, bytes32("p"));
        vm.stopPrank();
    }

    function test_escalationAboveTheLine_councilApprovesAndPays() public onlyRehearsal {
        vm.prank(agent);
        (Verdict v, bytes32 id) = wallet.pay(address(USDC), vendor, 160 * ONE, bytes32("big"));
        assertTrue(v == Verdict.ESCALATE);
        assertEq(USDC.balanceOf(vendor), 0);
        vm.prank(cA);
        council.approve(id);
        assertEq(USDC.balanceOf(vendor), 0, "one of two");
        vm.prank(cB);
        council.approve(id);
        assertEq(USDC.balanceOf(vendor), 160 * ONE);
    }

    function test_noCouncil_aboveTheLine_isDeniedWithAReason() public onlyRehearsal {
        ArcanumWallet bare = _newWallet(bytes32("bare"));
        _fund(bare);
        vm.startPrank(owner);
        _config(bare);
        vm.stopPrank();
        vm.prank(agent);
        vm.expectRevert(_denied(Reason.ESCALATION_THRESHOLD));
        bare.pay(address(USDC), vendor, 160 * ONE, bytes32("big"));
    }

    // ------------------------------------------------ freezes

    function _oracleFreeze() internal {
        // The real score signer's key is never used here: the Safe (impersonated) swaps in a test
        // signer on this throwaway fork, which is also the kill-switch path.
        vm.prank(safe);
        oracle.setSigner(vm.addr(signerKey));
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(oracle),
                address(wallet),
                uint256(900),
                oracle.scoreNonce(address(wallet)),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(signerKey, MessageHashUtils.toEthSignedMessageHash(digest));
        oracle.submitScore(address(wallet), 900, deadline, abi.encodePacked(r, s, v));
        oracle.triggerFreeze(address(wallet), "score");
    }

    function test_oracleFreeze_ownerClearsAtOnce_underTheDelay() public onlyRehearsal {
        _protect(wallet, 1 * ONE);
        _oracleFreeze();
        assertTrue(wallet.frozen());
        assertTrue(wallet.oracleFrozen());
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.Frozen.selector);
        wallet.pay(address(USDC), vendor, 10 * ONE, bytes32("p"));
        vm.prank(owner);
        wallet.unfreeze();
        assertFalse(wallet.frozen());
    }

    function test_guardianFreeze_stillNeedsTheDelay() public onlyRehearsal {
        _protect(wallet, 1 * ONE);
        vm.prank(g1);
        guardians.freeze(address(wallet), "x");
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.unfreeze();
        bytes memory data = abi.encodeCall(ArcanumWallet.unfreeze, ());
        vm.prank(owner);
        wallet.schedule(data);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(1, data);
        assertFalse(wallet.frozen());
    }

    // ------------------------------------------------ race and recovery

    function test_guardianCancelAll_wipesAQueuedOwnerWithdrawal() public onlyRehearsal {
        _protect(wallet, 1 * ONE);
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(USDC), sink, 900 * ONE));
        vm.prank(owner);
        wallet.schedule(drain);
        vm.prank(g1);
        guardians.cancelQueued(address(wallet));
        vm.prank(g2);
        guardians.cancelQueued(address(wallet));
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        assertEq(USDC.balanceOf(sink), 0);
    }

    function test_thiefQueuesDrain_guardianRecoveryLandsFirst() public onlyRehearsal {
        _protect(wallet, 1 * ONE);
        uint256 t0 = block.timestamp;
        bytes memory drain =
            abi.encodeCall(ArcanumWallet.withdraw, (address(USDC), sink, 900 * ONE));
        bytes memory dropDelay = abi.encodeCall(ArcanumWallet.setOwnerDelay, (0));
        vm.startPrank(owner); // the thief holds the owner key
        wallet.schedule(drain);
        wallet.schedule(dropDelay);
        vm.stopPrank();

        vm.warp(t0 + 1 days - 1 hours);
        address newOwner = makeAddr("newOwner");
        vm.prank(g1);
        guardians.voteRecovery(address(wallet), newOwner);
        vm.prank(g2);
        guardians.voteRecovery(address(wallet), newOwner);

        vm.warp(t0 + 1 days - 1 hours + RECOVERY);
        assertLt(block.timestamp, t0 + DELAY, "recovery is due before the first queued item");
        guardians.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner);

        vm.warp(t0 + DELAY + 1);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(2, dropDelay);
        assertEq(USDC.balanceOf(sink), 0);
        assertEq(USDC.balanceOf(address(wallet)), 1_000 * ONE);
    }

    // ------------------------------------------------ coupling and zero allowance

    function test_couplingRefusals() public onlyRehearsal {
        vm.startPrank(owner);
        wallet.ownerCall(
            address(guardians),
            abi.encodeCall(GuardianModule.configure, (_guardianList(), 2, RECOVERY))
        );
        wallet.setInstantAllowance(address(USDC), 1 * ONE);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(2 days);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(RECOVERY + 1 days - 1);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();
        // With the delay armed, a recovery delay that breaks the margin is refused.
        vm.prank(address(wallet));
        vm.expectRevert(GuardianModule.InvalidConfig.selector);
        guardians.configure(_guardianList(), 2, DELAY);
    }

    function test_zeroAllowance_everyWithdrawalIsScheduledAndVetoable() public onlyRehearsal {
        _protect(wallet, 0);
        vm.prank(owner);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(address(USDC), owner, 1);

        bytes memory pull = abi.encodeCall(ArcanumWallet.withdraw, (address(USDC), owner, 50 * ONE));
        vm.prank(owner);
        (bytes32 id,) = wallet.schedule(pull);
        vm.prank(g1);
        guardians.veto(address(wallet), id);
        vm.prank(g2);
        guardians.veto(address(wallet), id);
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, pull);

        // Without a veto the owner's scheduled withdrawal still goes through.
        vm.prank(owner);
        wallet.schedule(pull);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(2, pull);
        assertEq(USDC.balanceOf(owner), 50 * ONE);
    }

    /// A wallet made by the live factory points back at it, and its runtime code hash is what the
    /// app pins as WALLET_CODE_HASH.
    function test_liveFactoryWallet_codeHashAndFactory() public onlyRehearsal {
        assertEq(address(wallet.factory()), address(factory));
        bytes32 pinned = 0xe62ac06e3aa52762b3b60e84b32476f19caf1a23a178ab54088d482341593ee3;
        assertEq(address(wallet).codehash, pinned);
        // Another owner and another salt give the same runtime code: the app pins one hash.
        address other = makeAddr("otherOwner");
        vm.prank(other);
        address second = factory.createWallet(other, bytes32("second"));
        assertEq(second.codehash, pinned);
    }
}
