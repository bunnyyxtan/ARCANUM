// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { ArcanumBase } from "./ArcanumBase.sol";
import { ArcanumWallet } from "../../src/protocol/ArcanumWallet.sol";
import { GatewayBurnIntentAdapter } from "../../src/protocol/adapters/GatewayBurnIntentAdapter.sol";
import { ISignatureAdapter } from "../../src/protocol/interfaces/IArcanumProtocol.sol";

contract GatewayBurnIntentAdapterTest is ArcanumBase {
    bytes4 internal constant MAGIC = 0x1626ba7e;

    GatewayBurnIntentAdapter internal gateway;
    address internal gatewayWallet;

    function setUp() public {
        setUpProtocol();
        setUpWallet();
        // Any contract works as the Gateway address here; the real one is checked on an Arc fork
        // in ArcForkTest.
        gatewayWallet = address(escalations);
        gateway = _gatewayAdapter(gatewayWallet);
        bytes32 kind = factory.SIGNATURE_ADAPTER();
        vm.prank(timelock);
        factory.setApproved(kind, address(gateway), true);
        vm.prank(owner);
        wallet.setAdapter(address(gateway), true);
    }

    function _gatewayAdapter(address gatewayWallet_) internal returns (GatewayBurnIntentAdapter) {
        uint32[] memory domains = new uint32[](1);
        domains[0] = 6;
        address[] memory tokens = new address[](1);
        tokens[0] = address(0xC1);
        return new GatewayBurnIntentAdapter(
            gatewayWallet_, address(0xC0), address(usdc), 26, domains, tokens
        );
    }

    function _intent(uint256 value, uint256 maxFee)
        internal
        view
        returns (GatewayBurnIntentAdapter.Intent memory)
    {
        return GatewayBurnIntentAdapter.Intent({
            maxBlockHeight: block.number + 1_000,
            maxFee: maxFee,
            destinationDomain: 6,
            destinationContract: bytes32(uint256(0xC0)),
            destinationToken: bytes32(uint256(0xC1)),
            destinationRecipient: bytes32(uint256(uint160(vendor))),
            destinationCaller: bytes32(0),
            value: value,
            salt: keccak256("salt"),
            expiry: block.timestamp + 30 minutes
        });
    }

    function _approve(GatewayBurnIntentAdapter.Intent memory intent) internal returns (bytes32) {
        vm.prank(agent);
        return wallet.approveSignature(address(gateway), abi.encode(intent));
    }

    function test_constructorRejectsAddressesWithoutCode() public {
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        _gatewayAdapter(address(0x1234));
        uint32[] memory domains = new uint32[](1);
        address[] memory tokens = new address[](1);
        tokens[0] = address(0xC1);
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        new GatewayBurnIntentAdapter(
            gatewayWallet, address(0xC0), address(0x1234), 26, domains, tokens
        );
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        new GatewayBurnIntentAdapter(gatewayWallet, address(0), address(usdc), 26, domains, tokens);
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        new GatewayBurnIntentAdapter(
            gatewayWallet, address(0xC0), address(usdc), 26, domains, new address[](0)
        );
        tokens[0] = address(0);
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        new GatewayBurnIntentAdapter(
            gatewayWallet, address(0xC0), address(usdc), 26, domains, tokens
        );
    }

    function test_buildCountsValuePlusMaxFeeToTheRecipient() public view {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(40 * USDC, 2 * USDC);
        ISignatureAdapter.Authorization memory auth =
            gateway.build(address(wallet), abi.encode(intent));
        assertEq(auth.token, address(usdc));
        assertEq(auth.recipient, vendor);
        assertEq(auth.amount, 42 * USDC);
        assertEq(auth.expiry, intent.expiry);
        assertEq(auth.hash, gateway.digest(address(wallet), intent));
    }

    function test_buildRejectsZeroValue() public {
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(_intent(0, 1)));
    }

    function test_buildRejectsNonEvmRecipient() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(1 * USDC, 0);
        intent.destinationRecipient = bytes32(uint256(uint160(vendor)) | (uint256(1) << 160));
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(intent));
    }

    function test_buildRejectsZeroRecipient() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(1 * USDC, 0);
        intent.destinationRecipient = bytes32(0);
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        gateway.build(address(wallet), abi.encode(intent));
    }

    function test_digestBindsWalletAndEveryField() public view {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(5 * USDC, 1);
        bytes32 base = gateway.digest(address(wallet), intent);
        assertTrue(base != gateway.digest(address(0xBEEF), intent));

        GatewayBurnIntentAdapter.Intent memory changed = _intent(5 * USDC, 1);
        changed.destinationDomain = 7;
        assertTrue(base != gateway.digest(address(wallet), changed));
        changed = _intent(5 * USDC, 1);
        changed.destinationCaller = bytes32(uint256(1));
        assertTrue(base != gateway.digest(address(wallet), changed));
        changed = _intent(5 * USDC, 1);
        changed.maxBlockHeight += 1;
        assertTrue(base != gateway.digest(address(wallet), changed));
        changed = _intent(5 * USDC, 1);
        changed.salt = bytes32(0);
        assertTrue(base != gateway.digest(address(wallet), changed));
        // Expiry is the wallet's own approval window, not part of what Gateway signs.
        changed = _intent(5 * USDC, 1);
        changed.expiry += 1;
        assertEq(base, gateway.digest(address(wallet), changed));
    }

    function test_encodeHasCircleLayout() public view {
        bytes memory encoded = gateway.encode(address(wallet), _intent(5 * USDC, 1));
        // 4 magic + 32 maxBlockHeight + 32 maxFee + 4 spec length + 340 spec.
        assertEq(encoded.length, 412);
        assertEq(bytes4(encoded), bytes4(0x070afbc2));
    }

    function test_walletSignsApprovedIntentOnly() public {
        bytes32 hash = _approve(_intent(40 * USDC, 1 * USDC));
        assertEq(wallet.isValidSignature(hash, ""), MAGIC);
        (uint256 day,) = wallet.agentSpent(agent, address(usdc));
        assertEq(day, 41 * USDC);

        GatewayBurnIntentAdapter.Intent memory other = _intent(41 * USDC, 1 * USDC);
        assertTrue(wallet.isValidSignature(gateway.digest(address(wallet), other), "") != MAGIC);
    }

    function test_intentAboveAgentLimitIsRefused() public {
        // Agent per-tx limit is 300; 299 plus a 2 fee goes over it.
        vm.prank(agent);
        vm.expectRevert();
        wallet.approveSignature(address(gateway), abi.encode(_intent(299 * USDC, 2 * USDC)));
    }

    function test_blockedRecipientIsRefused() public {
        vm.prank(owner);
        wallet.blockVendor(vendor);
        vm.prank(agent);
        vm.expectRevert();
        wallet.approveSignature(address(gateway), abi.encode(_intent(10 * USDC, 0)));
    }

    function test_maxBlockHeightIsBoundedToAboutADay() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(10 * USDC, 0);
        intent.maxBlockHeight = block.number + gateway.MAX_BLOCKS_AHEAD();
        _approve(intent);

        intent = _intent(11 * USDC, 0);
        intent.maxBlockHeight = block.number + gateway.MAX_BLOCKS_AHEAD() + 1;
        vm.prank(agent);
        vm.expectRevert(GatewayBurnIntentAdapter.InvalidParams.selector);
        wallet.approveSignature(address(gateway), abi.encode(intent));
    }

    function test_sameIntentCannotBeApprovedTwice() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(10 * USDC, 0);
        _approve(intent);
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.approveSignature(address(gateway), abi.encode(intent));
    }

    function test_revokedIntentStopsSigning() public {
        bytes32 hash = _approve(_intent(10 * USDC, 0));
        vm.prank(owner);
        wallet.revokeSignature(hash);
        assertTrue(wallet.isValidSignature(hash, "") != MAGIC);
    }

    function test_revokedIntentCannotBeApprovedAgain() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(10 * USDC, 0);
        bytes32 hash = _approve(intent);
        vm.prank(owner);
        wallet.revokeSignature(hash);
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.approveSignature(address(gateway), abi.encode(intent));
        assertTrue(wallet.isValidSignature(hash, "") != MAGIC);
    }

    function test_hashRevokedBeforeApprovalCanNeverBeApproved() public {
        GatewayBurnIntentAdapter.Intent memory intent = _intent(10 * USDC, 0);
        bytes32 hash = gateway.digest(address(wallet), intent);
        vm.prank(owner);
        wallet.revokeSignature(hash);
        vm.prank(agent);
        vm.expectRevert(ArcanumWallet.InvalidConfig.selector);
        wallet.approveSignature(address(gateway), abi.encode(intent));
        assertTrue(wallet.isValidSignature(hash, "") != MAGIC);
    }

    function test_expiredIntentStopsSigning() public {
        bytes32 hash = _approve(_intent(10 * USDC, 0));
        vm.warp(block.timestamp + 31 minutes);
        assertTrue(wallet.isValidSignature(hash, "") != MAGIC);
    }
}
