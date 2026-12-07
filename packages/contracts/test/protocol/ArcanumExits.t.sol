// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { MessageHashUtils } from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

import { MockUSDC } from "../../src/mocks/MockUSDC.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice The anomaly oracle and the owner's guaranteed exit.
contract ArcanumExitsTest is ArcanumBase {
    function setUp() public {
        setUpProtocol();
        setUpWallet();
    }

    function _signScore(uint256 sigmaBps, uint256 deadline) internal view returns (bytes memory) {
        bytes32 digest = keccak256(
            abi.encodePacked(
                "ARCANUM_ANOMALY_SCORE",
                block.chainid,
                address(oracle),
                address(wallet),
                sigmaBps,
                oracle.scoreNonce(address(wallet)),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(oracleKey, MessageHashUtils.toEthSignedMessageHash(digest));
        return abi.encodePacked(r, s, v);
    }

    function test_anomalyOracleFreezesOptedInWallet() public {
        uint256 deadline = block.timestamp + 1 hours;
        oracle.submitScore(address(wallet), 900, deadline, _signScore(900, deadline));
        oracle.triggerFreeze(address(wallet), "score 900");
        assertTrue(wallet.frozen());
        vm.expectRevert(ArcanumWallet.Frozen.selector);
        _pay(agent, 1 * USDC);
    }

    function test_anomalyOracleRespectsOptOutAndThreshold() public {
        uint256 deadline = block.timestamp + 1 hours;
        oracle.submitScore(address(wallet), 400, deadline, _signScore(400, deadline));
        vm.expectRevert();
        oracle.triggerFreeze(address(wallet), "below threshold");

        bytes32 oracleKeyId = wallet.ANOMALY_ORACLE();
        vm.prank(owner);
        wallet.rotateModule(oracleKeyId, address(0));
        oracle.submitScore(address(wallet), 900, deadline, _signScore(900, deadline));
        vm.expectRevert();
        oracle.triggerFreeze(address(wallet), "opted out");
        assertFalse(wallet.frozen());
    }

    function test_strangerCannotFreezeThroughWallet() public {
        vm.prank(stranger);
        vm.expectRevert(ArcanumWallet.NotAnomalyOracle.selector);
        wallet.triggerFreeze("x");
    }

    /// Rule 6: with the owner delay on and guardians vetoing every scheduled withdrawal, the
    /// owner still drains USDC at the instant allowance, frozen or not.
    function test_ownerAlwaysExitsEvenIfGuardiansVetoEverything() public {
        vm.startPrank(owner);
        _configureGuardians(_guardians(), 2, 2 days);
        wallet.setInstantAllowance(address(usdc), 2_500 * USDC);
        wallet.setOwnerDelay(7 days);
        wallet.freeze("lockdown");
        bytes memory all =
            abi.encodeCall(ArcanumWallet.withdraw, (address(usdc), owner, 10_000 * USDC));
        (bytes32 id,) = wallet.schedule(all);
        vm.stopPrank();
        vm.prank(guardianA);
        guardianModule.veto(address(wallet), id);
        vm.prank(guardianB);
        guardianModule.veto(address(wallet), id);

        for (uint256 day = 0; day < 4; ++day) {
            vm.prank(owner);
            wallet.withdraw(address(usdc), owner, 2_500 * USDC);
            vm.warp(block.timestamp + 25 hours);
        }
        assertEq(usdc.balanceOf(address(wallet)), 0);
        assertEq(usdc.balanceOf(owner), 10_000 * USDC);
    }

    /// Owner can always rescue an unknown token through a scheduled withdrawal.
    function test_ownerRescuesUnlistedTokenAfterDelay() public {
        vm.startPrank(owner);
        wallet.setInstantAllowance(address(usdc), 1 * USDC);
        wallet.setOwnerDelay(1 days);
        vm.stopPrank();
        MockUSDC stray = new MockUSDC();
        stray.mint(address(wallet), 77e18);
        bytes memory data = abi.encodeCall(ArcanumWallet.withdraw, (address(stray), owner, 77e18));
        vm.prank(owner);
        wallet.schedule(data);
        vm.warp(block.timestamp + 1 days);
        wallet.execute(1, data);
        assertEq(stray.balanceOf(owner), 77e18);
    }
}
