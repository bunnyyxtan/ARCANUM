// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { FeeController } from "../../src/protocol/FeeController.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// The fee quote, the volume record and the fee transfer are all wrapped so that a broken fee
/// path never blocks a payment. An agent chooses the gas limit of its own transaction, so it
/// could try a limit where one of those calls runs out of gas while the payment still finishes.
/// This sweeps gas limits from just below the smallest that pays up to well past it and
/// requires that no successful payment skips the fee. A plain `forge test` takes every 97th
/// limit to stay inside the default test gas budget. The full one-gas sweep:
///   FEE_GAS_SWEEP=true forge test --match-contract FeeGasLimitTest --isolate \
///     --gas-limit 9223372036854775807
/// --isolate makes every attempt start cold, as a real transaction does.
contract FeeGasLimitTest is ArcanumBase {
    uint256 internal constant AMOUNT = 50 * USDC;
    uint256 internal constant FEE = 150_000; // 0.3% of 50 USDC
    uint256 internal constant SWEEP = 120_000;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
        FeeController.Tier[] memory tiers = new FeeController.Tier[](1);
        tiers[0] = FeeController.Tier(0, 30);
        vm.prank(timelock);
        fees.setTokenFee(address(usdc), 0, 0, tiers);
    }

    function _attempt(uint256 gasLimit) internal returns (bool ok, uint256 fee) {
        uint256 state = vm.snapshotState();
        uint256 before = usdc.balanceOf(treasury);
        vm.prank(agent);
        (ok,) = address(wallet).call{ gas: gasLimit }(
            abi.encodeCall(ArcanumWallet.pay, (address(usdc), vendor, AMOUNT, bytes32("memo")))
        );
        fee = usdc.balanceOf(treasury) - before;
        vm.revertToState(state);
    }

    function _smallestPayingLimit() internal returns (uint256 low) {
        uint256 high = 2_000_000;
        (bool ok,) = _attempt(high);
        assertTrue(ok, "pays with ample gas");
        low = 21_000;
        while (low < high) {
            uint256 mid = (low + high) / 2;
            (ok,) = _attempt(mid);
            if (ok) high = mid;
            else low = mid + 1;
        }
    }

    function test_noGasLimitPaysWithoutTheFee() public {
        uint256 start = _smallestPayingLimit();
        uint256 lowest = start > 2_000 ? start - 2_000 : 0;
        uint256 stride = vm.envOr("FEE_GAS_SWEEP", false) ? 1 : 97;
        for (uint256 g = lowest; g < start + SWEEP; g += stride) {
            (bool ok, uint256 fee) = _attempt(g);
            if (ok) assertEq(fee, FEE, string.concat("paid without fee at gas ", vm.toString(g)));
        }
    }
}
