// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";

import { AnomalyOracle } from "../../../src/AnomalyOracle.sol";
import { VendorRegistry } from "../../../src/VendorRegistry.sol";
import { ArcanumFactory } from "../../../src/protocol/ArcanumFactory.sol";
import { ArcanumWallet } from "../../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../../src/protocol/FeeController.sol";
import { GuardianModule } from "../../../src/protocol/GuardianModule.sol";
import {
    IEscalationCouncil,
    IFeeController,
    IGuardianModule
} from "../../../src/protocol/interfaces/IArcanumProtocol.sol";
import { MockUSDC } from "../../../src/mocks/MockUSDC.sol";

/// Proves, on a fork of Arc Mainnet, what a brand-new wallet of the current code protects and in
/// which order an owner must set protection up. The new set is deployed inside the test (it is
/// not on chain yet); the fork only supplies the chain. Run:
/// `ARC_FORK=true ARC_RPC_URL=https://rpc.mainnet.arc.io forge test --match-contract ProtectionSetupFork`.
/// vm.prank stands in for the owner and guardian keys.
contract ProtectionSetupForkTest is Test {
    ArcanumFactory internal factory;
    GuardianModule internal guardians;
    address internal constant USDC = 0x3600000000000000000000000000000000000000;

    address internal owner = makeAddr("owner");
    address internal thief = owner; // a stolen owner key is the same address
    address internal g1 = makeAddr("g1");
    address internal g2 = makeAddr("g2");
    address internal g3 = makeAddr("g3");
    address internal sink = makeAddr("sink");
    address internal newOwner = makeAddr("newOwner");

    ArcanumWallet internal wallet;

    uint256 internal constant ALLOWANCE = 100e6;
    uint256 internal constant RECOVERY = 2 days;
    /// The shortest owner delay the contracts allow next to a 2 day recovery delay.
    uint256 internal constant DELAY = 3 days;

    bool internal enabled;

    /// Skipped unless ARC_FORK=true, like ArcFork.t.sol, so a plain `forge test` stays offline.
    modifier onlyFork() {
        if (!enabled) return;
        _;
    }

    function setUp() public {
        enabled = vm.envOr("ARC_FORK", false);
        if (!enabled) return;
        vm.createSelectFork(vm.envOr("ARC_RPC_URL", string("https://rpc.mainnet.arc.io")));
        // The real USDC is a native-backed system contract that the local EVM cannot execute, so a
        // plain ERC-20 stands in at the same address. Every check here concerns the wallet.
        vm.etch(USDC, address(new MockUSDC()).code);

        address safe = makeAddr("safe");
        address timelock = makeAddr("timelock");
        guardians = new GuardianModule();
        FeeController fees = new FeeController(timelock, USDC, safe, safe);
        factory = new ArcanumFactory(
            timelock,
            IFeeController(address(fees)),
            ArcanumFactory.Defaults({
                escalationManager: IEscalationCouncil(address(new EscalationCouncil())),
                vendorRegistry: new VendorRegistry(),
                anomalyOracle: address(new AnomalyOracle(safe, makeAddr("signer"), 1 days)),
                guardianModule: IGuardianModule(address(guardians))
            }),
            new address[](0)
        );
        vm.prank(owner);
        wallet = ArcanumWallet(payable(factory.createWallet(owner, bytes32("protection-test"))));
        MockUSDC(USDC).mint(address(wallet), 1_000e6);
    }

    function _guardians() internal view returns (address[] memory gs) {
        gs = new address[](3);
        gs[0] = g1;
        gs[1] = g2;
        gs[2] = g3;
    }

    function _configureGuardians() internal {
        wallet.ownerCall(
            address(guardians),
            abi.encodeCall(GuardianModule.configure, (_guardians(), 2, RECOVERY))
        );
    }

    /// The recommended order: guardians, then allowance, then delay.
    function _protect() internal {
        vm.startPrank(owner);
        _configureGuardians();
        wallet.setInstantAllowance(USDC, ALLOWANCE);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();
    }

    function test_newWallet_startsUnprotected_andOwnerKeyDrainsAtOnce() public onlyFork {
        assertEq(wallet.ownerDelay(), 0);
        assertEq(wallet.instantAllowance(USDC), 0);
        (address[] memory gs,,) = guardians.guardiansOf(address(wallet));
        assertEq(gs.length, 0);

        vm.prank(thief);
        wallet.withdraw(USDC, sink, 1_000e6);
        assertEq(IERC20Like(USDC).balanceOf(sink), 1_000e6);
    }

    /// A zero allowance is an owner option: every withdrawal is then scheduled and vetoable.
    function test_delayCanBeTurnedOn_withAZeroAllowance_andEveryWithdrawalIsScheduled()
        public
        onlyFork
    {
        vm.startPrank(owner);
        wallet.setOwnerDelay(DELAY);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(USDC, sink, 1);
        vm.stopPrank();
    }

    /// With guardians, the delay must be the recovery delay plus a day, so a short one is refused.
    function test_delayBelowTheRecoveryDelayPlusADay_isRefused() public onlyFork {
        vm.startPrank(owner);
        _configureGuardians();
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(RECOVERY + 1 days - 1);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.setOwnerDelay(1 days);
        wallet.setOwnerDelay(RECOVERY + 1 days);
        vm.stopPrank();
    }

    function test_protected_capsDirectWithdrawals_perDay() public onlyFork {
        _protect();
        assertEq(wallet.ownerDelay(), DELAY);

        vm.prank(thief);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(USDC, sink, ALLOWANCE + 1);

        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);
        vm.prank(thief);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(USDC, sink, 1);

        // The cap refills with the rolling day.
        vm.warp(block.timestamp + 25 hours);
        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);
        assertEq(IERC20Like(USDC).balanceOf(sink), 2 * ALLOWANCE);
    }

    function test_protected_loosening_mustWait_andLoweringIsImmediate() public onlyFork {
        _protect();

        // The real attack: swap in guardians the thief controls. It must wait like any loosening.
        address[] memory attackers = new address[](2);
        attackers[0] = makeAddr("attacker1");
        attackers[1] = makeAddr("attacker2");

        vm.startPrank(thief);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setInstantAllowance(USDC, 10 * ALLOWANCE);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.setOwnerDelay(0);
        vm.expectRevert(ArcanumWallet.NotAuthorized.selector);
        wallet.ownerCall(
            address(guardians), abi.encodeCall(GuardianModule.configure, (attackers, 2, RECOVERY))
        );

        wallet.setInstantAllowance(USDC, ALLOWANCE / 2);
        vm.stopPrank();
        assertEq(wallet.instantAllowance(USDC), ALLOWANCE / 2);
    }

    function test_protected_guardianThreshold_vetoesAThiefsScheduledLoosening() public onlyFork {
        _protect();
        bytes memory loosen = abi.encodeCall(ArcanumWallet.setInstantAllowance, (USDC, 1_000e6));

        vm.prank(thief);
        (bytes32 id, uint256 eta) = wallet.schedule(loosen);

        vm.prank(g1);
        guardians.veto(address(wallet), id);
        assertGt(wallet.queuedEta(id), 0, "one guardian is below the threshold");
        vm.prank(g2);
        guardians.veto(address(wallet), id);
        assertEq(wallet.queuedEta(id), 0, "threshold reached: action cancelled");

        vm.warp(eta + 1);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, loosen);
        assertEq(wallet.instantAllowance(USDC), ALLOWANCE);
    }

    function test_protected_withoutGuardians_thiefLoosens_afterTheDelay() public onlyFork {
        vm.startPrank(owner);
        wallet.setInstantAllowance(USDC, ALLOWANCE);
        wallet.setOwnerDelay(DELAY);
        vm.stopPrank();

        bytes memory loosen = abi.encodeCall(ArcanumWallet.setInstantAllowance, (USDC, 1_000e6));
        vm.prank(thief);
        wallet.schedule(loosen);
        vm.warp(block.timestamp + DELAY);
        wallet.execute(1, loosen);
        assertEq(wallet.instantAllowance(USDC), 1_000e6, "nobody was there to veto");
    }

    function test_guardianRecovery_removesTheThief_andOwnerCannotCancelAlone() public onlyFork {
        _protect();
        vm.prank(g1);
        guardians.voteRecovery(address(wallet), newOwner);
        vm.prank(g2);
        guardians.voteRecovery(address(wallet), newOwner);

        // The stolen owner key alone cannot stop it: cancelling needs one guardian as well.
        vm.prank(thief);
        guardians.cancelRecovery(address(wallet));

        vm.warp(block.timestamp + RECOVERY);
        guardians.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner);
        assertEq(wallet.ownerDelay(), 0, "recovery switches the delay off for the new owner");

        vm.prank(thief);
        vm.expectRevert();
        wallet.withdraw(USDC, sink, 1);
    }

    /// While guardians wait out the recovery delay, a stolen key keeps refilling its allowance.
    /// With a 2 day recovery delay that is two withdrawals: at 0h and at 25h, never a third.
    function test_exposure_overAPendingRecovery_isAllowanceTimesWindows() public onlyFork {
        _protect();

        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);

        vm.prank(g1);
        guardians.voteRecovery(address(wallet), newOwner);
        vm.prank(g2);
        guardians.voteRecovery(address(wallet), newOwner);

        vm.warp(block.timestamp + 25 hours);
        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);

        vm.warp(block.timestamp + 23 hours); // 48h after the votes: recovery is due
        vm.prank(thief);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(USDC, sink, 1);

        guardians.executeRecovery(address(wallet));
        assertEq(wallet.owner(), newOwner);
        assertEq(IERC20Like(USDC).balanceOf(sink), 2 * ALLOWANCE);
    }

    /// A withdrawal in the last second of an hour is the worst case: its bucket clears at the next
    /// hour boundary after 24 hours, so the refill comes after 24 hours and 1 second, not 25 hours.
    function test_refill_canComeAfter24hAnd1s_whenFirstWithdrawalIsLastSecondOfAnHour()
        public
        onlyFork
    {
        _protect();
        vm.warp((block.timestamp / 1 hours + 1) * 1 hours - 1);

        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);

        vm.warp(block.timestamp + 24 hours);
        vm.prank(thief);
        vm.expectRevert(ArcanumWallet.AllowanceExceeded.selector);
        wallet.withdraw(USDC, sink, 1);

        vm.warp(block.timestamp + 1);
        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);
        assertEq(IERC20Like(USDC).balanceOf(sink), 2 * ALLOWANCE);
    }

    /// Owner delay at the coupling minimum (recovery delay plus a day): guardians who start the
    /// recovery inside that day land it before a scheduled full withdrawal matures, and recovery
    /// wipes the queue. The old rule let the withdrawal win.
    function test_delayAtTheCouplingMinimum_recoveryStartedInsideTheMarginWins() public onlyFork {
        _protect(); // owner delay 3 days, recovery delay 2 days
        bytes memory drain = abi.encodeCall(ArcanumWallet.withdraw, (USDC, sink, 1_000e6));
        vm.prank(thief);
        wallet.schedule(drain);
        vm.warp(block.timestamp + 1 days - 1 hours);
        vm.prank(g1);
        guardians.voteRecovery(address(wallet), newOwner);
        vm.prank(g2);
        guardians.voteRecovery(address(wallet), newOwner);

        vm.warp(block.timestamp + RECOVERY);
        guardians.executeRecovery(address(wallet));
        vm.warp(block.timestamp + DELAY);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        assertEq(IERC20Like(USDC).balanceOf(address(wallet)), 1_000e6);
    }

    /// Guardians who notice late cancel everything queued at once.
    function test_cancelAll_wipesTheQueue_beforeItMatures() public onlyFork {
        _protect();
        bytes memory drain = abi.encodeCall(ArcanumWallet.withdraw, (USDC, sink, 1_000e6));
        vm.prank(thief);
        wallet.schedule(drain);
        vm.warp(block.timestamp + DELAY - 1 hours);
        vm.prank(g1);
        guardians.cancelQueued(address(wallet));
        vm.prank(g2);
        guardians.cancelQueued(address(wallet));
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
    }

    /// Owner delay longer than the recovery delay: recovery lands first and wipes the queue.
    function test_delayLongerThanRecovery_recoveryWipesTheQueue() public onlyFork {
        _protect();
        vm.prank(owner);
        wallet.setOwnerDelay(5 days); // lengthening is immediate
        bytes memory drain = abi.encodeCall(ArcanumWallet.withdraw, (USDC, sink, 1_000e6));
        vm.prank(thief);
        wallet.schedule(drain);
        vm.prank(g1);
        guardians.voteRecovery(address(wallet), newOwner);
        vm.prank(g2);
        guardians.voteRecovery(address(wallet), newOwner);

        vm.warp(block.timestamp + RECOVERY);
        guardians.executeRecovery(address(wallet));
        vm.warp(block.timestamp + 5 days);
        vm.expectRevert(ArcanumWallet.NotQueued.selector);
        wallet.execute(1, drain);
        assertEq(IERC20Like(USDC).balanceOf(address(wallet)), 1_000e6);
    }

    function test_freeze_stopsAgents_notTheOwnersAllowedWithdrawals() public onlyFork {
        _protect();
        vm.prank(g1);
        guardians.freeze(address(wallet), "stolen key");
        assertTrue(wallet.frozen());

        vm.prank(thief);
        wallet.withdraw(USDC, sink, ALLOWANCE);
        assertEq(IERC20Like(USDC).balanceOf(sink), ALLOWANCE);
    }
}

interface IERC20Like {
    function balanceOf(address) external view returns (uint256);
}
