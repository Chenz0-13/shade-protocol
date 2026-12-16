// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {ShadrBase} from "./ShadrBase.sol";
import {WorkBond} from "../../src/shadr/WorkBond.sol";
import {Governed} from "../../src/shadr/Governed.sol";
import {SlhDsaVerifier} from "../../src/pq/SlhDsaVerifier.sol";
import {IPqSigVerifier} from "../../src/pq/IPqSigVerifier.sol";
import {ICoverLedger, IFeeRouter, IShadrToken} from "../../src/shadr/interfaces/IShadr.sol";

/// Hybrid (ECDSA + SLH-DSA) attestor evidence and on-chain relay commitments.
/// SLH-DSA signatures come from tools/pq/gen_workbond_fixtures.mjs (noble, public test seeds).
contract WorkBondPqTest is ShadrBase {
    uint256 internal constant ATT_KEY = 0xA77E57;
    uint256 internal constant REL_KEY = 0xA11CE5;
    bytes32 internal constant CLEAN = keccak256("clean");
    bytes32 internal constant SANCTIONED = keccak256("sanctioned");

    SlhDsaVerifier internal pqVerifier_;
    string internal fx;
    bytes internal pkA;
    bytes internal pkR;
    address internal attestor;
    address internal relayer;
    address internal p;
    // Cached so the signing helpers make no external calls (they run between vm.prank/expectRevert and the call).
    bytes32 internal domainSep;
    bytes32 internal attestTypehash;
    bytes32 internal relayTypehash;
    bytes32 internal keyTypehash;

    function setUp() public override {
        super.setUp();
        p = address(pool);
        pqVerifier_ = new SlhDsaVerifier(63, 7, 12, 14, 4, 30);
        bond.setPqVerifier(pqVerifier_);
        domainSep = bond.DOMAIN_SEPARATOR();
        attestTypehash = bond.ATTEST_TYPEHASH();
        relayTypehash = bond.RELAY_TYPEHASH();
        keyTypehash = bond.PQ_KEY_TYPEHASH();
        fx = vm.readFile("test/fixtures/pq/workbond_sigs.json");
        pkA = vm.parseJsonBytes(fx, ".pkA");
        pkR = vm.parseJsonBytes(fx, ".pkR");
        attestor = vm.addr(ATT_KEY);
        relayer = vm.addr(REL_KEY);
        _fundAndBond(attestor, 1, 200_000e18);
        _fundAndBond(relayer, 0, 100_000e18);
    }

    function _fundAndBond(address who, uint8 role, uint256 amount) internal {
        token.transfer(who, amount);
        vm.startPrank(who);
        token.approve(address(bond), type(uint256).max);
        bond.bond(role, amount);
        vm.stopPrank();
    }

    // ---- messages (deterministic from setUp) ----

    function _digest(bytes32 structHash) internal view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", domainSep, structHash));
    }

    function _keyProof(address operator, bytes memory pk) internal view returns (bytes32) {
        return _digest(keccak256(abi.encode(keyTypehash, operator, keccak256(pk), address(pqVerifier_))));
    }

    function _attest(bytes32 verdict) internal view returns (bytes32) {
        return keccak256(abi.encode(attestTypehash, attestor, uint256(5), uint64(3), verdict));
    }

    function _messages() internal view returns (string[] memory names, bytes32[] memory msgs) {
        names = new string[](4);
        msgs = new bytes32[](4);
        names[0] = "popA";
        msgs[0] = _keyProof(attestor, pkA);
        names[1] = "popR";
        msgs[1] = _keyProof(relayer, pkR);
        names[2] = "attA";
        msgs[2] = _digest(_attest(CLEAN));
        names[3] = "attB";
        msgs[3] = _digest(_attest(SANCTIONED));
    }

    function _sig(string memory name) internal view returns (bytes memory) {
        (string[] memory names, bytes32[] memory msgs) = _messages();
        bytes32 expected;
        for (uint256 i; i < names.length; ++i) {
            if (keccak256(bytes(names[i])) == keccak256(bytes(name))) expected = msgs[i];
        }
        bytes32 signed = vm.parseJsonBytes32(fx, string.concat(".sigs.", name, ".msg"));
        require(signed == expected, "fixture message is stale: run tools/pq/gen_workbond_fixtures.mjs");
        return vm.parseJsonBytes(fx, string.concat(".sigs.", name, ".sig"));
    }

    function _ecdsa(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _hybrid(bytes32 verdict, string memory pqName) internal view returns (WorkBond.HybridVerdict memory) {
        return WorkBond.HybridVerdict(verdict, _ecdsa(ATT_KEY, _digest(_attest(verdict))), _sig(pqName));
    }

    function _registerAttestor() internal {
        vm.prank(attestor);
        bond.registerPqKey(pkA, _sig("popA"));
    }

    function test_PrintWorkBondPqMessages() public view {
        (string[] memory names, bytes32[] memory msgs) = _messages();
        for (uint256 i; i < names.length; ++i) {
            console.log("PQMSG", names[i], vm.toString(msgs[i]));
        }
        console.log("PQCTX chainId", block.chainid);
        console.log("PQCTX bond", address(bond));
        console.log("PQCTX verifier", address(pqVerifier_));
        console.log("PQCTX attestor", attestor);
    }

    // ---- registration ----

    function testLocalDigestsMatchTheContract() public view {
        assertEq(_keyProof(attestor, pkA), bond.pqKeyProofDigest(attestor, pkA, address(pqVerifier_)));
        assertEq(keyTypehash, keccak256("OperatorPqKey(address operator,bytes pqPublicKey,address verifier)"));
    }

    function testRegisterPqKeyOnceWithAValidProof() public {
        _registerAttestor();
        (address v, bytes memory key) = bond.pqKeyOf(attestor);
        assertEq(v, address(pqVerifier_));
        assertEq(key, pkA);
        vm.prank(attestor);
        vm.expectRevert(WorkBond.PqKeyExists.selector);
        bond.registerPqKey(pkR, _sig("popR"));
    }

    function testRegisterRejectsAProofForSomeoneElseAndKeyReuse() public {
        // The relayer's proof does not register the relayer's key for the attestor.
        vm.prank(attestor);
        vm.expectRevert(WorkBond.BadPqKey.selector);
        bond.registerPqKey(pkR, _sig("popR"));
        _registerAttestor();
        // The same key cannot be registered by another operator, even with a valid proof shape.
        vm.prank(relayer);
        vm.expectRevert(WorkBond.BadPqKey.selector);
        bond.registerPqKey(pkA, _sig("popA"));
        vm.prank(relayer);
        vm.expectRevert(WorkBond.BadPqKey.selector);
        bond.registerPqKey(hex"00", _sig("popR"));
    }

    function testPqVerifierIsGovernedAndMustBeAContract() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(Governed.NotGoverned.selector);
        bond.setPqVerifier(pqVerifier_);
        vm.expectRevert(Governed.ZeroAddress.selector);
        bond.setPqVerifier(IPqSigVerifier(address(0xBEEF)));
    }

    function testRegistrationNeedsAVerifier() public {
        WorkBond fresh = new WorkBond(
            address(this), IShadrToken(address(token)), ICoverLedger(address(ledger)), IFeeRouter(address(router))
        );
        vm.prank(attestor);
        vm.expectRevert(WorkBond.NoPqVerifier.selector);
        fresh.registerPqKey(pkA, _sig("popA"));
    }

    function testChangingTheVerifierDoesNotTouchRegisteredKeys() public {
        _registerAttestor();
        bond.setPqVerifier(new SlhDsaVerifier(63, 7, 12, 14, 4, 30));
        (address v,) = bond.pqKeyOf(attestor);
        assertEq(v, address(pqVerifier_));
        bond.challengeAttestorHybrid(attestor, 5, 3, _hybrid(CLEAN, "attA"), _hybrid(SANCTIONED, "attB"));
        (uint256 amount,,) = bond.bonds(attestor, 1);
        assertEq(amount, 100_000e18);
    }

    // ---- hybrid attestor evidence ----

    function testHybridEquivocationIsSlashedOnce() public {
        _registerAttestor();
        WorkBond.HybridVerdict memory a = _hybrid(CLEAN, "attA");
        WorkBond.HybridVerdict memory b = _hybrid(SANCTIONED, "attB");
        vm.expectRevert(WorkBond.NotAFault.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, a);
        address challenger = address(0xC0FFEE);
        vm.prank(challenger);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
        (uint256 amount,,) = bond.bonds(attestor, 1);
        assertEq(amount, 100_000e18);
        assertEq(token.balanceOf(challenger), 20_000e18);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
    }

    /// The quantum case: the attacker has the attestor's ECDSA key (here: vm.sign with it) but not the SLH-DSA key.
    function testEcdsaOnlyEvidenceIsRefusedOnceAPqKeyIsRegistered() public {
        _registerAttestor();
        bytes memory sigA = _ecdsa(ATT_KEY, _digest(_attest(CLEAN)));
        bytes memory sigB = _ecdsa(ATT_KEY, _digest(_attest(SANCTIONED)));
        vm.expectRevert(WorkBond.PqKeyRequired.selector);
        bond.challengeAttestor(attestor, 5, 3, CLEAN, sigA, SANCTIONED, sigB);
        // Valid ECDSA halves with PQ halves for the wrong statements: refused.
        WorkBond.HybridVerdict memory a = WorkBond.HybridVerdict(CLEAN, sigA, _sig("attB"));
        WorkBond.HybridVerdict memory b = WorkBond.HybridVerdict(SANCTIONED, sigB, _sig("attA"));
        vm.expectRevert(WorkBond.BadSignature.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
        // A key-proof signature is not an attestation signature (different context and digest).
        a.pqSig = _sig("popA");
        b.pqSig = _sig("attB");
        vm.expectRevert(WorkBond.BadSignature.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
        (uint256 amount,,) = bond.bonds(attestor, 1);
        assertEq(amount, 200_000e18);
    }

    function testHybridPathNeedsARegisteredKeyAndTheRightEcdsaSigner() public {
        WorkBond.HybridVerdict memory a = _hybrid(CLEAN, "attA");
        WorkBond.HybridVerdict memory b = _hybrid(SANCTIONED, "attB");
        vm.expectRevert(WorkBond.PqKeyRequired.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
        _registerAttestor();
        b.ecdsaSig = _ecdsa(0xBADBAD, _digest(_attest(SANCTIONED)));
        vm.expectRevert(WorkBond.BadSignature.selector);
        bond.challengeAttestorHybrid(attestor, 5, 3, a, b);
    }

    // ---- on-chain relay commitments ----

    function testCommittedRelayerThatMissesTheDeadlineIsSlashed() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        vm.prank(relayer);
        bond.commitRelay(p, 91, 1e15, deadline);
        vm.expectRevert(WorkBond.TooEarly.selector);
        bond.challengeRelayCommitment(relayer, p, 91);
        vm.warp(deadline + 1);
        address user = address(0x05E5);
        vm.prank(user);
        bond.challengeRelayCommitment(relayer, p, 91);
        (uint256 amount,,) = bond.bonds(relayer, 0);
        assertEq(amount, 90_000e18);
        assertEq(token.balanceOf(user), 2_000e18);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.challengeRelayCommitment(relayer, p, 91);
    }

    function testRelayCommitmentFaultsNeedACommitmentAndAnUnspentNullifier() public {
        vm.expectRevert(WorkBond.NotAFault.selector);
        bond.challengeRelayCommitment(relayer, p, 92);
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        vm.startPrank(relayer);
        bond.commitRelay(p, 92, 0, deadline);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.commitRelay(p, 92, 0, deadline);
        vm.expectRevert(WorkBond.OutOfBounds.selector);
        bond.commitRelay(p, 93, 0, uint64(vm.getBlockTimestamp()));
        vm.expectRevert(WorkBond.UnknownPool.selector);
        bond.commitRelay(address(0xD00D), 93, 0, deadline);
        vm.stopPrank();
        pool.setSpent(92);
        vm.warp(deadline + 1);
        vm.expectRevert(WorkBond.NotAFault.selector);
        bond.challengeRelayCommitment(relayer, p, 92);
    }

    function testOneFaultPerNullifierAcrossBothRelayPaths() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        vm.prank(relayer);
        bond.commitRelay(p, 94, 0, deadline);
        bytes memory sig = _ecdsa(
            REL_KEY, _digest(keccak256(abi.encode(relayTypehash, relayer, p, uint256(94), uint256(0), deadline)))
        );
        vm.warp(deadline + 1);
        bond.challengeRelayer(relayer, p, 94, 0, deadline, sig);
        vm.expectRevert(WorkBond.AlreadyDone.selector);
        bond.challengeRelayCommitment(relayer, p, 94);
    }

    function testRelayerWithAPqKeyIsHeldToOnChainCommitmentsOnly() public {
        vm.prank(relayer);
        bond.registerPqKey(pkR, _sig("popR"));
        uint64 deadline = uint64(vm.getBlockTimestamp() + 1 hours);
        bytes memory sig = _ecdsa(
            REL_KEY, _digest(keccak256(abi.encode(relayTypehash, relayer, p, uint256(95), uint256(0), deadline)))
        );
        vm.prank(relayer);
        bond.commitRelay(p, 95, 0, deadline);
        vm.warp(deadline + 1);
        vm.expectRevert(WorkBond.PqKeyRequired.selector);
        bond.challengeRelayer(relayer, p, 95, 0, deadline, sig);
        bond.challengeRelayCommitment(relayer, p, 95);
        (uint256 amount,,) = bond.bonds(relayer, 0);
        assertEq(amount, 90_000e18);
    }
}
