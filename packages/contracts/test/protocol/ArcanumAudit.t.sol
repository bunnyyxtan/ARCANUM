// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { EscalationCouncil } from "../../src/protocol/EscalationCouncil.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import {
    AgentLimits,
    Reason,
    TokenConfig,
    Verdict
} from "../../src/protocol/interfaces/IArcanumProtocol.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice 6-decimal token that moves `value` to the fee recipient plus 3x `value` from the
///         sender to `extraSink` whenever the destination is the fee recipient. The payment leg
///         (to anyone else) moves exactly `value`, so the wallet's exact-delta check passes.
contract TaxedFeeToken is ERC20 {
    address public immutable feeSink;
    address public immutable extraSink;

    constructor(address feeSink_, address extraSink_) ERC20("Taxed", "TAX") {
        feeSink = feeSink_;
        extraSink = extraSink_;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (from != address(0) && to == feeSink) {
            super._update(from, extraSink, 3 * value);
        }
    }
}

/// @notice 6-decimal token whose transfer to the fee recipient honestly moves `value` but burns
///         `burnGas` extra gas doing it. An agent picks the transaction gas limit.
contract ExpensiveFeeLegToken is ERC20 {
    address public immutable feeSink;
    uint256 public burnGas = 12_000_000;

    constructor(address feeSink_) ERC20("Costly", "CST") {
        feeSink = feeSink_;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setBurn(uint256 burnGas_) external {
        burnGas = burnGas_;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to == feeSink && burnGas != 0) {
            uint256 target = gasleft() > burnGas ? gasleft() - burnGas : 0;
            uint256 sink;
            while (gasleft() > target) {
                unchecked {
                    ++sink;
                }
            }
        }
    }
}

/// @notice 6-decimal token whose transfer to the fee recipient burns its frame down to `leave`
///         gas. The fee leg always consumes the 63/64 it is forwarded.
contract GreedyFeeLegToken is ERC20 {
    address public immutable feeSink;
    uint256 public leave = 5_000;

    constructor(address feeSink_) ERC20("Greedy", "GRD") {
        feeSink = feeSink_;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to == feeSink) {
            uint256 sink;
            while (gasleft() > leave) {
                unchecked {
                    ++sink;
                }
            }
        }
    }
}

/// @notice PoCs for F-1 and F-2. Every test asserts the property the documentation promises and
///         fails on the code as shipped because the attack works.
contract ArcanumAuditTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    /// 30 bps tier on `token`; wallet caps 100 per tx / 100 a day / 1,000 a month; agent the same.
    function _armFeeToken(address token) internal {
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(token, 0, 0, tiers);
        vm.startPrank(owner);
        wallet.setToken(
            token,
            TokenConfig({
                enabled: true,
                perTx: 100 * USDC,
                daily: 100 * USDC,
                monthly: 1_000 * USDC,
                escalationAbove: 0
            })
        );
        wallet.setAgentLimits(
            agent,
            token,
            AgentLimits({ perTx: 100 * USDC, daily: 100 * USDC, monthly: 1_000 * USDC })
        );
        vm.stopPrank();
    }

    // ------------------------------------------------ F-1(a): counted more than was checked

    /// The caps are checked against `amount + quotedFee`; the ledger records
    /// `amount + actualFeeDelta`. A token that moves more than the quote on the fee leg puts the
    /// recorded spend — and the real outflow — over every cap.
    function test_capsHoldWhenTheFeeLegMovesMoreThanQuoted() public {
        TaxedFeeToken tax = new TaxedFeeToken(treasury, stranger);
        tax.mint(address(wallet), 10_000 * USDC);
        _armFeeToken(address(tax));

        // Quoted fee: 30 bps of 99.5 = 298,500, which passes the cap check. The token would move
        // 4 x 298,500 out of the wallet on the fee leg, so the wallet refuses the whole payment
        // (changed from the audit's expectation that it succeeds within the caps).
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.UnsupportedToken.selector);
        wallet.pay(address(tax), vendor, 99_500_000, bytes32("m")); // 99.5 USDC

        (uint256 day,) = wallet.walletSpent(address(tax));
        assertLe(day, 100 * USDC, "wallet daily cap exceeded");
        (uint256 agentDay,) = wallet.agentSpent(agent, address(tax));
        assertLe(agentDay, 100 * USDC, "agent daily cap exceeded");
    }

    /// The extra the fee leg pulls out of the wallet can be routed to the agent: the agent is
    /// paid value the caps never saw.
    function test_agentGetsValueBeyondTheCapsFromTheFeeLeg() public {
        TaxedFeeToken tax = new TaxedFeeToken(treasury, agent);
        tax.mint(address(wallet), 10_000 * USDC);
        _armFeeToken(address(tax));

        // Changed from the audit's expectation (payment succeeds): the wallet now refuses a fee
        // leg that moves more than quoted, so nothing reaches the agent or the vendor.
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.UnsupportedToken.selector);
        wallet.pay(address(tax), vendor, 99_500_000, bytes32("m"));

        assertEq(tax.balanceOf(vendor), 0, "payment refused");
        assertEq(tax.balanceOf(treasury), 0);
        assertEq(tax.balanceOf(agent), 0, "agent received value the caps never checked");
    }

    // ------------------------------------------------ F-1(b): the fee leg forwards all the gas

    /// The fee leg is `call(gas(), ...)`, so 63/64 of the remaining gas goes into the token and
    /// 1/64 comes back. For a token whose fee-leg transfer is much more expensive than the rest
    /// of the payment, the agent picks a gas limit that starves the fee leg (it runs out of gas,
    /// the fail-open path counts no fee) while the payment itself still completes.
    function test_agentCannotSkipTheFeeByBurningTheFeeLeg() public {
        ExpensiveFeeLegToken costly = new ExpensiveFeeLegToken(treasury);
        costly.mint(address(wallet), 10_000 * USDC);
        _armFeeToken(address(costly));

        // Warm every slot a payment touches with a first, cheap-fee-leg payment.
        costly.setBurn(0);
        vm.prank(agent);
        wallet.pay(address(costly), vendor, 10 * USDC, bytes32("w"));
        assertEq(costly.balanceOf(treasury), 30_000, "warm-up payment pays its fee");

        // The fee leg now has a fixed stipend. A token whose honest fee transfer burns 100k gas fits
        // it, so every gas limit that lets the payment finish also pays the fee: no starving
        // window (changed from the audit's 6M burn, which exceeds any stipend and then never
        // pays a fee whatever the agent does; the second half of this test covers that).
        costly.setBurn(100_000);
        bytes memory callData =
            abi.encodeCall(ArcanumWallet.pay, (address(costly), vendor, 10 * USDC, bytes32("m")));
        uint256 treasuryBefore = costly.balanceOf(treasury);
        uint256 vendorBefore = costly.balanceOf(vendor);
        bool skipped;
        uint256 gasUsed;
        // Ascending: below the window everything runs out of gas; the first gas limit whose
        // payment completes is the one that starves the fee leg. If the fee leg completed on
        // that first success, no starving window exists for this token.
        for (uint256 g = 3_000_000; g <= 8_000_000; g += 50_000) {
            vm.prank(agent);
            (bool ok,) = address(wallet).call{ gas: g }(callData);
            if (!ok) continue;
            if (costly.balanceOf(vendor) != vendorBefore + 10 * USDC) continue;
            if (costly.balanceOf(treasury) == treasuryBefore) {
                skipped = true;
                gasUsed = g;
            }
            break;
        }
        assertFalse(skipped, "agent skipped the fee by starving the fee leg of gas");
        if (skipped) emit log_named_uint("gas limit that skips the fee", gasUsed);

        // A token that needs far more than the stipend never pays a fee, at any gas limit: the
        // outcome does not depend on the agent, and the payment still goes through.
        costly.setBurn(6_000_000);
        vendorBefore = costly.balanceOf(vendor);
        treasuryBefore = costly.balanceOf(treasury);
        vm.prank(agent);
        (bool okBig,) = address(wallet).call{ gas: 1_000_000 }(callData);
        assertTrue(okBig, "payment goes through");
        assertEq(costly.balanceOf(vendor), vendorBefore + 10 * USDC);
        assertEq(costly.balanceOf(treasury), treasuryBefore, "fee skipped for every caller alike");
    }

    /// The other direction: a fee leg that burns whatever it is forwarded takes the whole payment
    /// down with it at a modest gas limit — the broken fee path blocks a user payment.
    function test_feeLegThatBurnsGasDoesNotBlockThePayment() public {
        GreedyFeeLegToken greedy = new GreedyFeeLegToken(treasury);
        greedy.mint(address(wallet), 10_000 * USDC);
        _armFeeToken(address(greedy));

        bytes memory callData =
            abi.encodeCall(ArcanumWallet.pay, (address(greedy), vendor, 10 * USDC, bytes32("m")));
        vm.prank(agent);
        (bool ok,) = address(wallet).call{ gas: 2_000_000 }(callData);
        assertTrue(ok, "the fee path must never block a payment");
    }

    // ------------------------------------------------ F-2: one council member bricks escalations

    /// `reject` by any single member is terminal, so the threshold can never be reached
    /// afterwards — every payment above the escalation line becomes unpayable for good.
    function test_aSingleCouncilMemberCannotBrickEscalatedPayments() public {
        // Changed from the audit's 2-of-2 council: with the threshold equal to the members, one
        // reject still closes the hold by design (approval can no longer reach it). The audit's
        // point holds for a 2-of-3 council, which is what this checks: one reject of three must
        // not stop the other two from approving.
        address councilC = address(0x3003);
        address[] memory members = new address[](3);
        members[0] = councilA;
        members[1] = councilB;
        members[2] = councilC;
        vm.prank(owner);
        wallet.ownerCall(
            address(escalations),
            abi.encodeCall(EscalationCouncil.configureWallet, (members, 2, 1 days))
        );

        vm.prank(agent);
        (Verdict verdict, bytes32 id) = wallet.pay(address(usdc), vendor, 200 * USDC, bytes32("m"));
        assertEq(uint8(verdict), uint8(Verdict.ESCALATE));

        vm.prank(councilC);
        escalations.reject(id); // one member of three objects

        // The other two (threshold 2) still approve it.
        vm.prank(councilA);
        (bool okA,) = address(escalations).call(abi.encodeCall(EscalationCouncil.approve, (id)));
        vm.prank(councilB);
        (bool okB,) = address(escalations).call(abi.encodeCall(EscalationCouncil.approve, (id)));

        assertTrue(okA && okB, "a lone reject bricked an escalation the council approves");
        assertEq(usdc.balanceOf(vendor), 200 * USDC, "council-approved payment was never released");
    }
}
