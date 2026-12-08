// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.24;

import { InvalidCategory, ZeroAddress } from "../../src/libraries/Errors.sol";
import { RestraintCategory } from "../../src/libraries/PolicyTypes.sol";
import { ArcanumBase } from "./ArcanumBase.sol";

/// @notice The vendor registry on its own: every wallet is its own namespace.
contract VendorRegistryTest is ArcanumBase {
    address private namespace = address(0xCAFE);
    address private listed = address(0xA11);

    function setUp() public {
        setUpProtocol();
    }

    function test_addVendorAllowsInNamespace() public {
        vm.prank(namespace);
        vendors.addVendor(listed, uint8(RestraintCategory.API), 25 * USDC, keccak256(bytes("api")));

        assertTrue(vendors.isAllowedFor(namespace, listed));
        assertFalse(vendors.isAllowedFor(address(0xB0B), listed));
        assertEq(vendors.getVendorFor(namespace, listed).perVendorCap, 25 * USDC);
    }

    function test_directNamespaceViewsUseCaller() public {
        bytes32 metadataHash = keccak256(bytes("caller namespace"));

        vm.prank(namespace);
        vendors.addVendor(listed, uint8(RestraintCategory.API), 25 * USDC, metadataHash);

        vm.startPrank(namespace);
        assertTrue(vendors.isAllowed(listed));
        assertFalse(vendors.isBlocked(listed));
        assertEq(vendors.getVendor(listed).metadataHash, metadataHash);
        vm.stopPrank();
    }

    function test_blockVendorOverridesAllowed() public {
        vm.startPrank(namespace);
        vendors.addVendor(listed, uint8(RestraintCategory.DATA), 0, keccak256(bytes("data")));
        vendors.blockVendor(listed);
        vm.stopPrank();

        assertFalse(vendors.isAllowedFor(namespace, listed));
        assertTrue(vendors.isBlockedFor(namespace, listed));
    }

    function test_removeVendorClearsState() public {
        vm.startPrank(namespace);
        vendors.addVendor(listed, uint8(RestraintCategory.OTHER), 0, keccak256(bytes("other")));
        vendors.removeVendor(listed);
        vm.stopPrank();

        assertFalse(vendors.isAllowedFor(namespace, listed));
        assertFalse(vendors.isBlockedFor(namespace, listed));
    }

    function test_invalidCategoryReverts() public {
        vm.expectRevert(InvalidCategory.selector);
        vm.prank(namespace);
        vendors.addVendor(listed, 99, 0, keccak256(bytes("bad")));
    }

    function test_zeroVendorReverts() public {
        vm.expectRevert(ZeroAddress.selector);
        vm.prank(namespace);
        vendors.blockVendor(address(0));
    }

    function test_zeroVendorRevertsOnAddAndRemove() public {
        vm.expectRevert(ZeroAddress.selector);
        vm.prank(namespace);
        vendors.addVendor(address(0), uint8(RestraintCategory.API), 0, bytes32(0));

        vm.expectRevert(ZeroAddress.selector);
        vm.prank(namespace);
        vendors.removeVendor(address(0));
    }
}
