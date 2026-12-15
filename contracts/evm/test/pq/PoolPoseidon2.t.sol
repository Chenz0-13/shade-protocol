// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolPoseidon2} from "../../src/pq/pool/PoolPoseidon2.sol";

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
}
