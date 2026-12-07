// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import {
    TransferAuthorizationAdapter
} from "../../src/protocol/adapters/TransferAuthorizationAdapter.sol";
import { Payment, Verdict } from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase, MockFiatToken } from "./ArcanumBase.sol";

/// @notice Drives the wallet with random agent activity and records every token that leaves it.
contract WalletHandler is Test {
    ArcanumWallet internal wallet;
    MockFiatToken internal usdc;
    EscalationCouncil internal escalations;
    TransferAuthorizationAdapter internal adapter;
    address internal owner;
    address internal treasury;
    address[2] internal agents;
    address[3] internal vendors;
    address internal councilA;
    address internal councilB;

    struct Outflow {
        uint256 time;
        uint256 agentIndex;
        uint256 total;
        uint256 fee;
    }

    Outflow[] public outflows;
    bytes32[] internal pending;
    uint256 internal nonce;
    uint256 public ownerOut;
    uint256 public agentPaid;
    uint256 public feesPaid;

    constructor(
        ArcanumWallet wallet_,
        MockFiatToken usdc_,
        EscalationCouncil escalations_,
        TransferAuthorizationAdapter adapter_,
        address owner_,
        address treasury_,
        address[2] memory agents_,
        address[3] memory vendors_,
        address councilA_,
        address councilB_
    ) {
        wallet = wallet_;
        usdc = usdc_;
        escalations = escalations_;
        adapter = adapter_;
        owner = owner_;
        treasury = treasury_;
        agents = agents_;
        vendors = vendors_;
        councilA = councilA_;
        councilB = councilB_;
    }

    function outflowCount() external view returns (uint256) {
        return outflows.length;
    }

    function _record(uint256 agentIndex, uint256 amount, uint256 fee) internal {
        outflows.push(Outflow(block.timestamp, agentIndex, amount + fee, fee));
        agentPaid += amount;
        feesPaid += fee;
    }

    function _measure() internal view returns (uint256) {
        return usdc.balanceOf(treasury);
    }

    function pay(uint256 agentSeed, uint256 vendorSeed, uint256 amount) external {
        uint256 a = agentSeed % 2;
        amount = bound(amount, 1, 400e6);
        uint256 feeBefore = _measure();
        vm.prank(agents[a]);
        try wallet.pay(address(usdc), vendors[vendorSeed % 3], amount, bytes32(0)) returns (
            Verdict verdict, bytes32 id
        ) {
            if (verdict == Verdict.ALLOW) _record(a, amount, _measure() - feeBefore);
            else if (verdict == Verdict.ESCALATE) pending.push(id);
        } catch { }
    }

    function payBatch(uint256 agentSeed, uint256 x, uint256 y) external {
        uint256 a = agentSeed % 2;
        Payment[] memory batch = new Payment[](2);
        batch[0] = Payment(address(usdc), vendors[0], bound(x, 1, 100e6), bytes32(0));
        batch[1] = Payment(address(usdc), vendors[1], bound(y, 1, 100e6), bytes32(0));
        uint256 feeBefore = _measure();
        vm.prank(agents[a]);
        try wallet.payBatch(batch) {
            uint256 fee = _measure() - feeBefore;
            _record(a, batch[0].amount + batch[1].amount, fee);
        } catch { }
    }

    function approveEscalation(uint256 seed) external {
        if (pending.length == 0) return;
        uint256 i = seed % pending.length;
        bytes32 id = pending[i];
        pending[i] = pending[pending.length - 1];
        pending.pop();
        EscalationCouncil.Escalation memory e = escalations.getEscalation(id);
        uint256 a = e.agent == agents[0] ? 0 : 1;
        uint256 vendorBefore = usdc.balanceOf(e.to);
        uint256 feeBefore = _measure();
        vm.prank(councilA);
        try escalations.approve(id) { }
        catch {
            return;
        }
        vm.prank(councilB);
        try escalations.approve(id) {
            if (usdc.balanceOf(e.to) > vendorBefore) _record(a, e.amount, _measure() - feeBefore);
        } catch { }
    }

    /// Approves an EIP-3009 authorization and uses it at once.
    function signAndUse(uint256 agentSeed, uint256 amount) external {
        uint256 a = agentSeed % 2;
        amount = bound(amount, 1, 100e6);
        bytes32 n = bytes32(++nonce);
        uint256 validBefore = block.timestamp + 30 minutes;
        address to = vendors[2];
        bytes memory params = abi.encode(false, address(usdc), to, amount, 0, validBefore, n);
        uint256 feeBefore = _measure();
        vm.prank(agents[a]);
        try wallet.approveSignature(address(adapter), params) {
            uint256 fee = _measure() - feeBefore;
            vm.prank(to);
            usdc.transferWithAuthorization(address(wallet), to, amount, 0, validBefore, n, "");
            _record(a, amount, fee);
        } catch { }
    }

    function ownerWithdraw(uint256 amount) external {
        amount = bound(amount, 1, 50e6);
        vm.prank(owner);
        try wallet.withdraw(address(usdc), owner, amount) {
            ownerOut += amount;
        } catch { }
    }

    function warp(uint256 seconds_) external {
        vm.warp(block.timestamp + bound(seconds_, 0, 3 hours));
    }
}

/// @notice The design's safety rules, checked after every random call sequence.
contract ArcanumInvariantsTest is ArcanumBase {
    WalletHandler internal handler;
    address[3] internal payees = [vendor, address(0x4002), address(0x4003)];
    uint256 internal startBalance;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
        usdc.mint(address(wallet), 90_000 * USDC);
        startBalance = usdc.balanceOf(address(wallet));
        vm.startPrank(owner);
        _addAgent(agentTwo);
        wallet.setAdapter(address(adapter), true);
        wallet.setInstantAllowance(address(usdc), 100 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.stopPrank();

        FeeController.Tier[] memory tiers = new FeeController.Tier[](2);
        tiers[0] = FeeController.Tier(0, 5);
        tiers[1] = FeeController.Tier(2_000 * USDC, 2);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 100 * USDC, 1 * USDC, tiers);

        handler = new WalletHandler(
            wallet,
            usdc,
            escalations,
            adapter,
            owner,
            treasury,
            [agent, agentTwo],
            payees,
            councilA,
            councilB
        );
        targetContract(address(handler));
    }

    function _windowSum(uint256 span, bool perAgent, uint256 agentIndex)
        internal
        view
        returns (uint256 sum)
    {
        uint256 n = handler.outflowCount();
        for (uint256 i = 0; i < n; ++i) {
            (uint256 time, uint256 a, uint256 total,) = handler.outflows(i);
            if (time + span <= block.timestamp) continue;
            if (perAgent && a != agentIndex) continue;
            sum += total;
        }
    }

    /// The handler must actually move money, or the invariants prove nothing.
    function afterInvariant() public view {
        assertGt(handler.outflowCount(), 0, "no payment went through in this run");
    }

    /// Rules 1 and 2: agent and wallet outflow, fees included, stay under the caps for any
    /// trailing 24 hours and 30 days.
    function invariant_agentAndWalletCapsHold() public view {
        assertLe(_windowSum(24 hours, true, 0), 600 * USDC, "agent 1 day");
        assertLe(_windowSum(24 hours, true, 1), 600 * USDC, "agent 2 day");
        assertLe(_windowSum(24 hours, false, 0), 1_000 * USDC, "wallet day");
        assertLe(_windowSum(30 days, true, 0), 3_000 * USDC, "agent 1 month");
        assertLe(_windowSum(30 days, true, 1), 3_000 * USDC, "agent 2 month");
        assertLe(_windowSum(30 days, false, 0), 5_000 * USDC, "wallet month");
    }

    /// Rule 4: every token that left went to a payee, the fee recipient or the owner.
    function invariant_fundsOnlyReachCheckedRecipients() public view {
        uint256 reached = usdc.balanceOf(payees[0]) + usdc.balanceOf(payees[1])
            + usdc.balanceOf(payees[2]) + usdc.balanceOf(treasury) + usdc.balanceOf(owner);
        assertEq(startBalance - usdc.balanceOf(address(wallet)), reached);
        assertEq(usdc.balanceOf(stranger), 0);
    }

    /// Rule 3: owner direct outflow per 24 hours stays inside the instant allowance.
    function invariant_ownerInstantAllowanceHolds() public view {
        assertLe(wallet.ownerWithdrawn(address(usdc)), 100 * USDC);
    }

    /// Rule 5: a hash the wallet never approved is never valid.
    function invariant_unapprovedHashIsNeverValid() public view {
        assertEq(wallet.isValidSignature(keccak256("never approved"), ""), bytes4(0xffffffff));
    }

    /// Rule 8: fees never exceed 0.3% of agent payments and are never charged on owner outflow.
    function invariant_feeCeilingHolds() public view {
        assertLe(handler.feesPaid() * 10_000, handler.agentPaid() * 30);
        assertEq(usdc.balanceOf(treasury), handler.feesPaid());
    }
}
