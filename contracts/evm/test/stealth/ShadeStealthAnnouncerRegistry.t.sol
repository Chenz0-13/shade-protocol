// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ShadeStealthAnnouncer} from "../../src/stealth/ShadeStealthAnnouncer.sol";
import {ShadeStealthRegistry} from "../../src/stealth/ShadeStealthRegistry.sol";
import {ShadeStealthLib} from "../../src/stealth/ShadeStealthLib.sol";
import {IERC6538Registry} from "../../src/stealth/IERC6538Registry.sol";

/// @notice ERC-5564 announcer and ERC-6538 registry tests. Testnet only, unaudited.
contract ShadeStealthAnnouncerRegistryTest is Test {
    ShadeStealthAnnouncer announcer;
    ShadeStealthRegistry registry;

    uint256 constant USER_PK = 0xA11CE;
    address user;

    event Announcement(
        uint256 indexed schemeId,
        address indexed stealthAddress,
        address indexed caller,
        bytes ephemeralPubKey,
        bytes metadata
    );

    function setUp() public {
        announcer = new ShadeStealthAnnouncer();
        registry = new ShadeStealthRegistry();
        user = vm.addr(USER_PK);
    }

    function eph1() internal pure returns (bytes memory e) {
        e = new bytes(33);
        e[0] = 0x02;
        e[1] = 0x11;
    }

    function eph3() internal pure returns (bytes memory e) {
        e = new bytes(1121);
        e[0] = 0x03;
        e[33] = 0x44;
        e[1120] = 0x55;
    }

    function meta1() internal pure returns (bytes memory m) {
        m = new bytes(66);
        m[0] = 0x02;
        m[33] = 0x03;
    }

    function meta3() internal pure returns (bytes memory m) {
        m = new bytes(1250);
        m[0] = 0x02;
        m[33] = 0x03;
        m[66] = 0x01;
    }

    function test_announceScheme1EmitsStandardEvent() public {
        bytes memory eph = eph1();
        bytes memory metadata = hex"abeeeeeeee";
        vm.expectEmit(true, true, true, true);
        emit Announcement(1, address(0x51ea), address(this), eph, metadata);
        announcer.announce(1, address(0x51ea), eph, metadata);
    }

    function test_announceScheme3EmitsStandardEvent() public {
        bytes memory eph = eph3();
        bytes memory metadata = hex"cd";
        vm.expectEmit(true, true, true, true);
        emit Announcement(3, address(0x51ea), address(this), eph, metadata);
        announcer.announce(3, address(0x51ea), eph, metadata);
    }

    function test_announceRejectsInvalidScheme() public {
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.UnsupportedScheme.selector, 2));
        announcer.announce(2, address(0x51ea), eph1(), hex"ab");
    }

    function test_announceRejectsMalformedScheme1Length() public {
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.BadEphemeralLength.selector, 1, 32));
        announcer.announce(1, address(0x51ea), new bytes(32), hex"ab");
    }

    function test_announceRejectsMalformedScheme3Length() public {
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.BadEphemeralLength.selector, 3, 1120));
        announcer.announce(3, address(0x51ea), new bytes(1120), hex"ab");
    }

    function test_announceRejectsEmptyMetadata() public {
        vm.expectRevert(ShadeStealthLib.EmptyMetadata.selector);
        announcer.announce(1, address(0x51ea), eph1(), "");
    }

    function testFuzz_announceRejectsWrongScheme1Length(uint8 len) public {
        vm.assume(len != 33);
        bytes memory eph = new bytes(len);
        if (len > 0) eph[0] = 0x02;
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.BadEphemeralLength.selector, 1, uint256(len)));
        announcer.announce(1, address(0x51ea), eph, hex"01");
    }

    function test_registerScheme1AndScheme3() public {
        vm.prank(user);
        registry.registerKeys(1, meta1());
        assertEq(registry.stealthMetaAddressOf(user, 1), meta1());
        vm.prank(user);
        registry.registerKeys(3, meta3());
        assertEq(registry.stealthMetaAddressOf(user, 3), meta3());
    }

    function test_registerRejectsBadMetaLength() public {
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(ShadeStealthLib.BadMetaAddressLength.selector, 1, 65));
        registry.registerKeys(1, new bytes(65));
    }

    function test_registerKeysOnBehalfScheme1() public {
        bytes memory meta = meta1();
        bytes32 structHash = keccak256(
            abi.encode(registry.ERC6538REGISTRY_ENTRY_TYPE_HASH(), uint256(1), keccak256(meta), registry.nonceOf(user))
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", registry.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(USER_PK, digest);
        registry.registerKeysOnBehalf(user, 1, abi.encodePacked(r, s, v), meta);
        assertEq(registry.stealthMetaAddressOf(user, 1), meta);
        assertEq(registry.nonceOf(user), 1);
    }

    function test_registerKeysOnBehalfScheme3() public {
        bytes memory meta = meta3();
        bytes32 structHash = keccak256(
            abi.encode(registry.ERC6538REGISTRY_ENTRY_TYPE_HASH(), uint256(3), keccak256(meta), registry.nonceOf(user))
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", registry.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(USER_PK, digest);
        registry.registerKeysOnBehalf(user, 3, abi.encodePacked(r, s, v), meta);
        assertEq(registry.stealthMetaAddressOf(user, 3), meta);
    }

    function test_registerKeysOnBehalfRejectsReplay() public {
        bytes memory meta = meta1();
        bytes32 structHash = keccak256(
            abi.encode(registry.ERC6538REGISTRY_ENTRY_TYPE_HASH(), uint256(1), keccak256(meta), uint256(0))
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", registry.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(USER_PK, digest);
        bytes memory sig = abi.encodePacked(r, s, v);
        registry.registerKeysOnBehalf(user, 1, sig, meta);
        vm.expectRevert(IERC6538Registry.ERC6538Registry__InvalidSignature.selector);
        registry.registerKeysOnBehalf(user, 1, sig, meta);
    }

    function test_clearRegistrationWithEmptyMeta() public {
        vm.startPrank(user);
        registry.registerKeys(1, meta1());
        registry.registerKeys(1, "");
        vm.stopPrank();
        assertEq(registry.stealthMetaAddressOf(user, 1).length, 0);
    }
}
