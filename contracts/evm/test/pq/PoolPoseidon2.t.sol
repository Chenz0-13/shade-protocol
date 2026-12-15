// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolPoseidon2} from "../../src/pq/pool/PoolPoseidon2.sol";
import {PoolPoseidon2Code} from "../../src/pq/pool/PoolPoseidon2Code.sol";
import {DataContract} from "./PoolStarkVerifier.t.sol";

contract P2Harness {
    function permute(uint256[16] memory s) external pure returns (uint256[16] memory) {
        PoolPoseidon2.permute(s);
        return s;
    }

    function compress(uint256[8] memory a, uint256[8] memory b) external pure returns (uint256[8] memory) {
        return PoolPoseidon2.compress(a, b);
    }
}

/// Poseidon2 (KoalaBear, width 16) against vectors produced by the Rust/Plonky3 implementation.
contract PoolPoseidon2Test is Test {
    P2Harness h;

    function setUp() public {
        h = new P2Harness();
    }

    function test_matches_plonky3_vectors() public view {
        string[] memory lines = vm.split(vm.readFile("test/fixtures/pq-pool/p2_vectors.txt"), "\n");
        uint256 checked;
        for (uint256 l = 0; l < lines.length; l++) {
            if (bytes(lines[l]).length == 0) continue;
            string[] memory p = vm.split(lines[l], ",");
            assertEq(p.length, 32);
            uint256[16] memory s;
            for (uint256 i = 0; i < 16; i++) {
                s[i] = vm.parseUint(p[i]);
            }
            uint256 g = gasleft();
            uint256[16] memory o = h.permute(s);
            if (checked == 0) console2.log("permute gas (incl. call)", g - gasleft());
            for (uint256 i = 0; i < 16; i++) {
                assertEq(o[i], vm.parseUint(p[16 + i]));
            }
            uint256[8] memory a;
            uint256[8] memory b;
            for (uint256 i = 0; i < 8; i++) {
                a[i] = s[i];
                b[i] = s[8 + i];
            }
            uint256[8] memory c = h.compress(a, b);
            for (uint256 i = 0; i < 8; i++) {
                assertEq(c[i], o[i]);
            }
            checked++;
        }
        assertGt(checked, 0);
    }

    function test_raw_bytecode_permutation_matches_vectors() public {
        address code = DataContract.deploy(vm.parseBytes(string.concat("0x", vm.readFile("test/fixtures/pq-pool/p2code.hex"))));
        assertEq(code.codehash, PoolPoseidon2Code.CODEHASH);
        assertEq(code.code.length, PoolPoseidon2Code.CODESIZE);
        string[] memory lines = vm.split(vm.readFile("test/fixtures/pq-pool/p2_vectors.txt"), "\n");
        uint256 checked;
        for (uint256 l = 0; l < lines.length; l++) {
            if (bytes(lines[l]).length == 0) continue;
            string[] memory p = vm.split(lines[l], ",");
            uint256[16] memory s;
            for (uint256 i = 0; i < 16; i++) {
                s[i] = vm.parseUint(p[i]);
            }
            bytes memory input = abi.encode(s);
            uint256 g = gasleft();
            (bool ok, bytes memory ret) = code.staticcall(input);
            uint256 used = g - gasleft();
            assertTrue(ok);
            if (checked == 0) console2.log("raw permute gas (incl. warm call)", used);
            uint256[16] memory o = abi.decode(ret, (uint256[16]));
            for (uint256 i = 0; i < 16; i++) {
                assertEq(o[i], vm.parseUint(p[16 + i]));
            }
            checked++;
        }
        assertGt(checked, 0);
        // non-canonical inputs below 2^64 hash like their reductions
        uint256[16] memory a;
        uint256[16] memory b;
        for (uint256 i = 0; i < 16; i++) {
            a[i] = i * 7 + 1;
            b[i] = a[i] + 2130706433 * (i + 3);
        }
        (, bytes memory ra) = code.staticcall(abi.encode(a));
        (, bytes memory rb) = code.staticcall(abi.encode(b));
        assertEq(keccak256(ra), keccak256(rb));
        assertEq(keccak256(ra), keccak256(abi.encode(h.permute(a))));
    }
}
