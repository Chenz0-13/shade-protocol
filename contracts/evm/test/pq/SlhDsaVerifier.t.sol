// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {SlhDsaVerifier} from "../../src/pq/SlhDsaVerifier.sol";

/// @notice SLH-DSA-SHA2-128s against (1) NIST's ACVP sigVer vectors for FIPS 205, pulled directly from
/// usnistgov/ACVP-Server gen-val/json-files/SLH-DSA-sigVer-FIPS205/internalProjection.json (vsId 53) by
/// tools/pq/acvp_fixtures.py, and (2) signatures made by noble-post-quantum (npm), an independent implementation.
contract SlhDsaVerifierTest is Test {
    SlhDsaVerifier internal slh;

    function setUp() public {
        slh = new SlhDsaVerifier(63, 7, 12, 14, 4, 30);
    }

    function _acvp(string memory name, bool internalInterface) internal view {
        string memory json = vm.readFile(string.concat("test/fixtures/pq/", name, ".json"));
        uint256 valid;
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".[", vm.toString(n), "]"))) ++n;
        assertEq(n, 14, "14 NIST cases");
        for (uint256 i; i < n; ++i) {
            string memory at = string.concat(".[", vm.toString(i), "]");
            bytes memory pk = vm.parseJsonBytes(json, string.concat(at, ".d_pk"));
            bytes memory message = vm.parseJsonBytes(json, string.concat(at, ".b_message"));
            bytes memory signature = vm.parseJsonBytes(json, string.concat(at, ".e_signature"));
            bool expected = vm.parseJsonBool(json, string.concat(at, ".c_ok"));
            bool got = internalInterface
                ? slh.verifyInternal(pk, message, signature)
                : slh.verify(pk, vm.parseJsonBytes(json, string.concat(at, ".a_ctx")), message, signature);
            assertEq(
                got,
                expected,
                string.concat(name, " tcId ", vm.toString(vm.parseJsonUint(json, string.concat(at, ".f_tcId"))))
            );
            if (expected) ++valid;
        }
        assertGt(valid, 0);
        assertLt(valid, n);
    }

    function test_NistAcvpInternal() public view {
        _acvp("acvp_sha2_128s_internal", true);
    }

    function test_NistAcvpExternalPure() public view {
        _acvp("acvp_sha2_128s_external", false);
    }

    function test_NobleSignaturesVerifyAndTamperingFails() public view {
        string memory json = vm.readFile("test/fixtures/pq/noble_sha2_128s.json");
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".[", vm.toString(n), "]"))) ++n;
        assertGe(n, 4);
        for (uint256 i; i < n; ++i) {
            string memory at = string.concat(".[", vm.toString(i), "]");
            bytes memory pk = vm.parseJsonBytes(json, string.concat(at, ".pk"));
            bytes memory ctx = vm.parseJsonBytes(json, string.concat(at, ".ctx"));
            bytes memory message = vm.parseJsonBytes(json, string.concat(at, ".msg"));
            bytes memory sig = vm.parseJsonBytes(json, string.concat(at, ".sig"));
            assertTrue(slh.verify(pk, ctx, message, sig), "noble signature verifies");
            // Flip a byte in each region: R, FORS, hypertree.
            uint256[3] memory spots = [uint256(3), 700, 7000];
            for (uint256 j; j < 3; ++j) {
                sig[spots[j]] ^= 0x80;
                assertFalse(slh.verify(pk, ctx, message, sig), "tampered signature fails");
                sig[spots[j]] ^= 0x80;
            }
            assertFalse(slh.verify(pk, bytes.concat(ctx, hex"01"), message, sig), "other context fails");
            if (message.length > 0) {
                message[0] ^= 0x01;
                assertFalse(slh.verify(pk, ctx, message, sig), "other message fails");
            }
        }
    }

    function test_MalformedLengths() public view {
        string memory json = vm.readFile("test/fixtures/pq/noble_sha2_128s.json");
        bytes memory pk = vm.parseJsonBytes(json, ".[0].pk");
        bytes memory ctx = vm.parseJsonBytes(json, ".[0].ctx");
        bytes memory message = vm.parseJsonBytes(json, ".[0].msg");
        bytes memory sig = vm.parseJsonBytes(json, ".[0].sig");
        assertEq(slh.SIGNATURE_BYTES(), 7856, "FIPS 205 Table 2");
        assertFalse(slh.verify(bytes.concat(pk, hex"00"), ctx, message, sig));
        assertFalse(slh.verify(pk, ctx, message, bytes.concat(sig, hex"00")));
        assertFalse(slh.verify(pk, ctx, message, ""));
        assertFalse(slh.verify("", ctx, message, sig));
        assertFalse(slh.verify(pk, new bytes(256), message, sig));
    }
}
