// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console} from "forge-std/Test.sol";
import {SlhDsaVerifier} from "../../src/pq/SlhDsaVerifier.sol";
import {IPqSigVerifier} from "../../src/pq/IPqSigVerifier.sol";
import {ShaderPQGuard} from "../../src/pq/ShaderPQGuard.sol";
import {ShaderPQStatus} from "../../src/pq/ShaderPQStatus.sol";
import {ShadrTimelock} from "../../src/shadr/ShadrTimelock.sol";

contract PQTarget {
    address public immutable timelock;
    uint256 public value;

    constructor(address timelock_) {
        timelock = timelock_;
    }

    function set(uint256 v) external {
        require(msg.sender == timelock, "only timelock");
        value = v;
    }
}

/// @notice ShaderPQGuard as ShadrTimelock's proposer. SLH-DSA signatures come from test/fixtures/pq/guard_sigs.json,
/// made by tools/pq/gen_guard_fixtures.mjs with noble-post-quantum (npm) (an independent implementation of FIPS 205).
/// ECDSA signatures are made in the test with vm.sign.
contract ShaderPQGuardTest is Test {
    uint256 internal constant ECDSA1 = 0xA11CE;
    uint256 internal constant ECDSA2 = 0xB0B;
    uint256 internal constant DEADLINE = 4_000_000_000;
    bytes32 internal constant SALT0 = keccak256("salt0");
    bytes32 internal constant SALT1 = keccak256("salt1");
    bytes32 internal constant SALT2 = keccak256("salt2");

    string internal fx;
    SlhDsaVerifier internal verifier;
    ShadrTimelock internal timelock;
    PQTarget internal target;
    ShaderPQGuard internal guard;
    ShaderPQStatus internal status;
    bytes internal pk1;
    bytes internal pk2;
    address internal guardAddr;
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 internal constant ACTION_TYPEHASH =
        keccak256("PQGuardAction(address target,bytes data,uint256 nonce,uint256 deadline)");
    bytes32 internal constant KEY_PROOF_TYPEHASH =
        keccak256("PQGuardKeyProof(address ecdsaKey,bytes pqPublicKey,address verifier)");

    function setUp() public {
        vm.warp(1_800_000_000);
        fx = vm.readFile("test/fixtures/pq/guard_sigs.json");
        pk1 = vm.parseJsonBytes(fx, ".pk1");
        pk2 = vm.parseJsonBytes(fx, ".pk2");
        verifier = new SlhDsaVerifier(63, 7, 12, 14, 4, 30);
        timelock = new ShadrTimelock(address(this), block.timestamp + 730 days);
        target = new PQTarget(address(timelock));
        guardAddr = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        // Bootstrap: the fixture generator runs the print test before any signature exists.
        if (!vm.keyExistsJson(fx, ".sigs.pop1.sig")) return;
        guard = new ShaderPQGuard(address(timelock), vm.addr(ECDSA1), verifier, pk1, _sig("pop1"));
        status = new ShaderPQStatus(address(timelock), address(guard), address(verifier).codehash);
    }

    // ---- signing messages (all computed from the deterministic setUp) ----

    function _domain() internal view returns (bytes32) {
        return
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("ShaderPQGuard"), keccak256("2"), block.chainid, guardAddr));
    }

    function _keyProof(address ecdsaKey, bytes memory pk) internal view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(KEY_PROOF_TYPEHASH, ecdsaKey, keccak256(pk), address(verifier)));
        return keccak256(abi.encodePacked("\x19\x01", _domain(), structHash));
    }

    function _actionStruct(bytes memory data, uint256 n) internal view returns (bytes32) {
        return keccak256(abi.encode(ACTION_TYPEHASH, address(timelock), keccak256(data), n, DEADLINE));
    }

    function _action(bytes memory data, uint256 n) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _domain(), _actionStruct(data, n)));
    }

    function _queue(address to, bytes memory call, bytes32 salt) internal pure returns (bytes memory) {
        return abi.encodeCall(ShadrTimelock.queue, (to, call, salt));
    }

    function _data0() internal view returns (bytes memory) {
        return _queue(address(target), abi.encodeCall(PQTarget.set, (42)), SALT0);
    }

    function _rotateCall() internal view returns (bytes memory) {
        return abi.encodeCall(
            ShaderPQGuard.rotateKeys, (vm.addr(ECDSA2), IPqSigVerifier(address(verifier)), pk2, _sigOrEmpty("pop2"))
        );
    }

    function _data1() internal view returns (bytes memory) {
        return _queue(guardAddr, _rotateCall(), SALT1);
    }

    function _data2() internal view returns (bytes memory) {
        return _queue(address(target), abi.encodeCall(PQTarget.set, (7)), SALT2);
    }

    function _messages() internal view returns (string[] memory names, bytes32[] memory msgs) {
        names = new string[](5);
        msgs = new bytes32[](5);
        // The guard address is known before deployment here because setUp is deterministic.
        names[0] = "pop1";
        msgs[0] = _keyProof(vm.addr(ECDSA1), pk1);
        names[1] = "pop2";
        msgs[1] = _keyProof(vm.addr(ECDSA2), pk2);
        names[2] = "act0";
        msgs[2] = _action(_data0(), 0);
        names[3] = "act1";
        msgs[3] = _action(_data1(), 1);
        names[4] = "act2";
        msgs[4] = _action(_data2(), 2);
    }

    function _sig(string memory name) internal view returns (bytes memory) {
        bytes32 expected;
        (string[] memory names, bytes32[] memory msgs) = _messages();
        for (uint256 i; i < names.length; ++i) {
            if (keccak256(bytes(names[i])) == keccak256(bytes(name))) expected = msgs[i];
        }
        bytes32 signedMsg = vm.parseJsonBytes32(fx, string.concat(".sigs.", name, ".msg"));
        require(
            signedMsg == expected,
            string.concat("fixture out of date for ", name, ": run tools/pq/gen_guard_fixtures.mjs")
        );
        return vm.parseJsonBytes(fx, string.concat(".sigs.", name, ".sig"));
    }

    function _sigOrEmpty(string memory name) internal view returns (bytes memory) {
        if (!vm.keyExistsJson(fx, string.concat(".sigs.", name, ".sig"))) return "";
        return vm.parseJsonBytes(fx, string.concat(".sigs.", name, ".sig"));
    }

    function _ecdsa(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    /// Prints every message the PQ key must sign. The fixture generator parses this output.
    function test_PrintSigningMessages() public view {
        (string[] memory names, bytes32[] memory msgs) = _messages();
        for (uint256 i; i < names.length; ++i) {
            console.log("PQMSG", names[i], vm.toString(msgs[i]));
        }
        // Inputs for the independent EIP-712 check (viem) in the fixture generator.
        console.log("PQCTX chainId", block.chainid);
        console.log("PQCTX guard", guardAddr);
        console.log("PQCTX timelock", address(timelock));
        console.log("PQCTX verifier", address(verifier));
        console.log("PQCTX ecdsa1", vm.addr(ECDSA1));
        console.log("PQDATA act0", vm.toString(_data0()));
    }

    function _handOver() internal {
        bytes memory call = abi.encodeCall(ShadrTimelock.setProposer, (address(guard)));
        timelock.queue(address(timelock), call, bytes32(0));
        vm.warp(block.timestamp + 14 days);
        timelock.execute(address(timelock), call, bytes32(0));
    }

    function _run(bytes memory data, uint256 n, uint256 key, string memory pqName) internal {
        guard.execute(data, DEADLINE, _ecdsa(key, _action(data, n)), _sig(pqName));
    }

    // ---- tests ----

    function test_TypehashesMatchContract() public view {
        assertEq(guard.ACTION_TYPEHASH(), ACTION_TYPEHASH);
        assertEq(guard.KEY_PROOF_TYPEHASH(), KEY_PROOF_TYPEHASH);
        assertEq(address(guard), guardAddr);
        assertEq(guard.keyProofDigest(vm.addr(ECDSA1), pk1, address(verifier)), _keyProof(vm.addr(ECDSA1), pk1));
        assertEq(guard.actionDigest(_data0(), 0, DEADLINE), _action(_data0(), 0));
    }

    function test_Eip712DomainAndDigests() public view {
        assertEq(guard.domainSeparator(), _domain());
        (bytes1 fields, string memory name, string memory version, uint256 chainId, address vc, bytes32 salt,) =
            guard.eip712Domain();
        assertEq(fields, hex"0f");
        assertEq(name, "ShaderPQGuard");
        assertEq(version, "2");
        assertEq(chainId, block.chainid);
        assertEq(vc, address(guard));
        assertEq(salt, bytes32(0));
        // viem's hashTypedData (an independent EIP-712 implementation) produced the same digests in the generator.
        assertEq(guard.actionDigest(_data0(), 0, DEADLINE), vm.parseJsonBytes32(fx, ".eip712.act0.digest"));
        assertEq(
            guard.keyProofDigest(vm.addr(ECDSA1), pk1, address(verifier)),
            vm.parseJsonBytes32(fx, ".eip712.pop1.digest")
        );
    }

    /// A signature made by a standard wallet API (viem signTypedData = eth_signTypedData_v4) is accepted as is.
    function test_AcceptsWalletTypedDataSignature() public {
        _handOver();
        bytes memory walletSig = vm.parseJsonBytes(fx, ".eip712.act0.ecdsaSig");
        assertEq(walletSig, _ecdsa(ECDSA1, _action(_data0(), 0)), "RFC 6979: same key, same digest, same signature");
        guard.execute(_data0(), DEADLINE, walletSig, _sig("act0"));
        assertEq(guard.nonce(), 1);
    }

    /// Signatures over anything but the typed digest are refused: the bare struct hash, the old v1 digest, and a
    /// typed digest for another guard address (another domain).
    function test_RejectsNonTypedOrOtherDomainEcdsa() public {
        _handOver();
        bytes memory data = _data0();
        bytes memory pq = _sig("act0");
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, _actionStruct(data, 0)), pq);
        bytes32 oldV1 = keccak256(
            abi.encode(
                keccak256(
                    "PQGuardAction(uint256 chainId,address guard,address target,bytes32 dataHash,uint256 nonce,uint256 deadline)"
                ),
                block.chainid,
                guardAddr,
                address(timelock),
                keccak256(data),
                0,
                DEADLINE
            )
        );
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, oldV1), pq);
        bytes32 otherDomain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("ShaderPQGuard"), keccak256("2"), block.chainid, address(0xBEEF))
        );
        bytes32 foreign = keccak256(abi.encodePacked("\x19\x01", otherDomain, _actionStruct(data, 0)));
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, foreign), pq);
    }

    function test_ConstructorNeedsKeyProof() public {
        bytes memory proof = _sig("pop1");
        proof[100] ^= 0x01;
        vm.expectRevert(ShaderPQGuard.BadKeyProof.selector);
        new ShaderPQGuard(address(timelock), vm.addr(ECDSA1), verifier, pk1, proof);
        vm.expectRevert(ShaderPQGuard.BadKey.selector);
        new ShaderPQGuard(address(timelock), vm.addr(ECDSA1), verifier, bytes.concat(pk1, hex"00"), _sig("pop1"));
        vm.expectRevert(ShaderPQGuard.BadTimelock.selector);
        new ShaderPQGuard(address(0xdead), vm.addr(ECDSA1), verifier, pk1, _sig("pop1"));
    }

    function test_StatusBeforeAndAfterHandover() public {
        ShaderPQStatus.Report memory r = status.report();
        assertFalse(r.governancePQLocked, "not locked while an ECDSA EOA is proposer");
        assertFalse(r.guardIsProposer);
        assertTrue(r.verifierApproved);
        assertFalse(r.proofSystemPQ);
        assertFalse(r.operatorSignaturesPQ);
        _handOver();
        assertTrue(status.isGovernancePQLocked(), "locked once the guard is proposer");
        ShaderPQStatus wrongHash = new ShaderPQStatus(address(timelock), address(guard), keccak256("other verifier"));
        assertFalse(wrongHash.isGovernancePQLocked(), "an unapproved verifier is not locked");
    }

    function test_HybridSignedQueueAndExecute() public {
        _handOver();
        _run(_data0(), 0, ECDSA1, "act0");
        assertEq(guard.nonce(), 1);
        vm.warp(block.timestamp + 14 days);
        timelock.execute(address(target), abi.encodeCall(PQTarget.set, (42)), SALT0);
        assertEq(target.value(), 42);
    }

    function test_RejectsBadSignatures() public {
        _handOver();
        bytes memory data = _data0();
        bytes32 digest = _action(data, 0);
        bytes memory pq = _sig("act0");
        // Wrong ECDSA key.
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA2, digest), pq);
        // Valid ECDSA (what a quantum attacker could forge) but a tampered PQ signature.
        bytes memory bad = pq;
        bad[5000] ^= 0x01;
        vm.expectRevert(ShaderPQGuard.BadPqSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, digest), bad);
        // PQ signature for another action.
        vm.expectRevert(ShaderPQGuard.BadPqSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, digest), _sig("act2"));
        // Empty PQ signature.
        vm.expectRevert(ShaderPQGuard.BadPqSignature.selector);
        guard.execute(data, DEADLINE, _ecdsa(ECDSA1, digest), "");
        // Different data under the same signatures.
        bytes memory other = _queue(address(target), abi.encodeCall(PQTarget.set, (43)), SALT0);
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(other, DEADLINE, _ecdsa(ECDSA1, digest), pq);
    }

    function test_NoReplayNoOtherChainNoExpired() public {
        _handOver();
        bytes memory data = _data0();
        bytes memory e = _ecdsa(ECDSA1, _action(data, 0));
        bytes memory pq = _sig("act0");
        uint256 snap = vm.snapshotState();
        vm.chainId(46630);
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, e, pq);
        vm.revertToState(snap);
        vm.warp(DEADLINE + 1);
        vm.expectRevert(ShaderPQGuard.Expired.selector);
        guard.execute(data, DEADLINE, e, pq);
        vm.revertToState(snap);
        guard.execute(data, DEADLINE, e, pq);
        vm.expectRevert(ShaderPQGuard.BadEcdsaSignature.selector);
        guard.execute(data, DEADLINE, e, pq);
    }

    function test_KeyRotationOnlyThroughTimelock() public {
        _handOver();
        vm.expectRevert(ShaderPQGuard.NotTimelock.selector);
        guard.rotateKeys(vm.addr(ECDSA2), verifier, pk2, _sig("pop2"));
        // Burn nonce 0 so the rotation is action 1.
        _run(_data0(), 0, ECDSA1, "act0");
        _run(_data1(), 1, ECDSA1, "act1");
        // Not applied for 14 days: the old keys still sign, the new ones do not.
        assertEq(guard.ecdsaKey(), vm.addr(ECDSA1));
        vm.warp(block.timestamp + 14 days);
        timelock.execute(address(guard), _rotateCall(), SALT1);
        assertEq(guard.ecdsaKey(), vm.addr(ECDSA2));
        assertEq(guard.pqPublicKey(), pk2);
        // New keys sign action 2.
        _run(_data2(), 2, ECDSA2, "act2");
        assertEq(guard.nonce(), 3);
        assertTrue(status.isGovernancePQLocked());
    }

    function test_KeysAreNeverReinstalled() public {
        vm.prank(address(timelock));
        vm.expectRevert(ShaderPQGuard.KeyReused.selector);
        guard.rotateKeys(vm.addr(ECDSA2), verifier, pk1, _sig("pop1"));
    }

    function test_RotationNeedsProofFromNewKey() public {
        bytes memory proof = _sig("pop2");
        proof[0] ^= 0x01;
        vm.prank(address(timelock));
        vm.expectRevert(ShaderPQGuard.BadKeyProof.selector);
        guard.rotateKeys(vm.addr(ECDSA2), verifier, pk2, proof);
        // A proof made for another ECDSA key does not carry over.
        vm.prank(address(timelock));
        vm.expectRevert(ShaderPQGuard.BadKeyProof.selector);
        guard.rotateKeys(vm.addr(ECDSA1), verifier, pk2, _sig("pop2"));
    }

    function test_Gas() public {
        _handOver();
        bytes memory data = _data0();
        bytes32 digest = _action(data, 0);
        bytes memory pq = _sig("act0");
        uint256 g = gasleft();
        bool ok = verifier.verify(pk1, guard.ACTION_CONTEXT(), abi.encodePacked(digest), pq);
        uint256 verifyGas = g - gasleft();
        assertTrue(ok);
        bytes memory e = _ecdsa(ECDSA1, digest);
        g = gasleft();
        guard.execute(data, DEADLINE, e, pq);
        uint256 execGas = g - gasleft();
        console.log("GAS slh-dsa-sha2-128s verify (execution only)", verifyGas);
        console.log("GAS guard.execute incl. timelock.queue (execution only)", execGas);
        console.log("PQ signature bytes", pq.length);
    }
}
