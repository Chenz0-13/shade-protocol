// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {PoolStarkVerifier} from "../../src/pq/pool/PoolStarkVerifier.sol";

/// Deploys a code-only data contract: runtime = 0x00 (STOP) || blob.
library DataContract {
    function deploy(bytes memory runtime) internal returns (address a) {
        uint256 len = runtime.length;
        bytes memory init = abi.encodePacked(hex"61", uint16(len), hex"80600c6000396000f3", runtime);
        assembly {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "data deploy");
    }
}

contract PoolStarkVerifierTest is Test {
    PoolStarkVerifier verifier;
    string constant FX = "test/fixtures/pq-pool/";

    function setUp() public {
        address prog = DataContract.deploy(vm.parseBytes(string.concat("0x", vm.readFile(string.concat(FX, "program.hex")))));
        address tab = DataContract.deploy(vm.parseBytes(string.concat("0x", vm.readFile(string.concat(FX, "tables.hex")))));
        verifier = new PoolStarkVerifier(prog, tab);
    }

    function fixture(string memory n) internal view returns (bytes memory proof, uint256[25] memory pv) {
        proof = vm.parseBytes(string.concat("0x", vm.readFile(string.concat(FX, "fixture_", n, ".hex"))));
        string[] memory parts = vm.split(vm.readFile(string.concat(FX, "fixture_", n, ".pv")), ",");
        require(parts.length == 25, "pv");
        for (uint256 i = 0; i < 25; i++) {
            pv[i] = vm.parseUint(parts[i]);
        }
    }

    function _check(string memory n) internal view {
        (bytes memory proof, uint256[25] memory pv) = fixture(n);
        uint256 g = gasleft();
        bool ok = verifier.verifyBatch(proof, pv);
        uint256 used = g - gasleft();
        assertTrue(ok);
        console2.log("items", n);
        console2.log("  proof bytes", proof.length);
        console2.log("  verify gas (execution, excl. calldata)", used);
    }

    function test_verify_batch_of_1() public view {
        _check("1");
    }

    function test_verify_batch_of_2() public view {
        _check("2");
    }

    function test_verify_batch_of_32() public view {
        _check("32");
    }

    function test_rejects_tampered_public_values() public {
        (bytes memory proof, uint256[25] memory pv) = fixture("1");
        for (uint256 i = 0; i < 25; i += 6) {
            uint256[25] memory bad = pv;
            bad[i] = (bad[i] + 1) % 2130706433;
            vm.expectRevert();
            verifier.verifyBatch(proof, bad);
        }
        uint256[25] memory big = pv;
        big[3] = 2130706433;
        vm.expectRevert();
        verifier.verifyBatch(proof, big);
    }

    function test_rejects_tampered_proof_bytes() public {
        (bytes memory proof,) = fixture("1");
        (, uint256[25] memory pv) = fixture("1");
        uint256[9] memory offs = [uint256(0), 5, 40, 70, 9000, 9100, 9300, proof.length - 1, proof.length - 700];
        for (uint256 i = 0; i < offs.length; i++) {
            bytes memory b = bytes.concat(proof);
            b[offs[i]] = bytes1(uint8(b[offs[i]]) ^ 1);
            vm.expectRevert();
            verifier.verifyBatch(b, pv);
        }
    }

    function test_rejects_truncated_and_extended_proofs() public {
        (bytes memory proof, uint256[25] memory pv) = fixture("1");
        bytes memory shortP = new bytes(proof.length - 1);
        for (uint256 i = 0; i < shortP.length; i++) {
            shortP[i] = proof[i];
        }
        vm.expectRevert();
        verifier.verifyBatch(shortP, pv);
        vm.expectRevert();
        verifier.verifyBatch(bytes.concat(proof, hex"00"), pv);
    }

    function test_revert_reasons_for_tampering() public view {
        (bytes memory proof, uint256[25] memory pv) = fixture("1");
        uint256[25] memory bad = pv;
        bad[17] = (bad[17] + 1) % 2130706433;
        uint256 g = gasleft();
        try verifier.verifyBatch(proof, bad) returns (bool) {
            revert("accepted");
        } catch (bytes memory reason) {
            console2.log("pv tamper reason", abi.decode(reason, (uint256)), "gas", g - gasleft());
        }
        bytes memory b = bytes.concat(proof);
        b[proof.length - 700] = bytes1(uint8(b[proof.length - 700]) ^ 1);
        try verifier.verifyBatch(b, pv) returns (bool) {
            revert("accepted");
        } catch (bytes memory reason) {
            console2.log("stream tamper reason", abi.decode(reason, (uint256)));
        }
    }

    function test_rejects_wrong_data_contracts() public {
        address junk = DataContract.deploy(hex"00aabb");
        vm.expectRevert(PoolStarkVerifier.BadDataContract.selector);
        new PoolStarkVerifier(junk, junk);
    }
}
