// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPqSigVerifier} from "./IPqSigVerifier.sol";

/// @title ShaderPQGuard
/// @notice A post-quantum governance root for ShadrTimelock. It is meant to hold the timelock's single proposer role.
/// Every action it takes needs TWO signatures over the same digest: the usual ECDSA key and a stateless hash-based
/// SLH-DSA-SHA2-128s key (FIPS 205). Breaking ECDSA with a quantum computer is therefore not enough to queue,
/// cancel or renounce anything; breaking SLH-DSA alone is not enough either.
///
/// Deliberately small (Shader-specific, unlike a general vault):
///  - Its only target is the timelock (fixed at deployment). It holds no funds, no modules, no agents, no gas tank.
///  - Stateless signatures only (no HSS/LMS one-time index to track, so a restored backup can never double-sign).
///  - Keys and the verifier change only through the timelock itself, so every key or scheme change is public for the
///    full 14-day delay. The new PQ key must prove possession, and no PQ key is ever installed twice.
///  - Anyone may submit a signed action (a relayer can pay gas); the digest binds chain, guard, target, data,
///    nonce and deadline, so it cannot be replayed or redirected.
///  - Both keys sign one EIP-712 typed-data digest (domain "ShaderPQGuard", version "2", chainId, this contract), so
///    a hardware wallet can show the action through eth_signTypedData_v4 instead of signing an opaque hash.
/// UNAUDITED testnet prototype.
contract ShaderPQGuard {
    bytes32 public constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("ShaderPQGuard");
    bytes32 private constant VERSION_HASH = keccak256("2");
    bytes32 public constant ACTION_TYPEHASH =
        keccak256("PQGuardAction(address target,bytes data,uint256 nonce,uint256 deadline)");
    bytes32 public constant KEY_PROOF_TYPEHASH =
        keccak256("PQGuardKeyProof(address ecdsaKey,bytes pqPublicKey,address verifier)");
    bytes public constant ACTION_CONTEXT = "shader/pq-guard/action/v1";
    bytes public constant KEY_PROOF_CONTEXT = "shader/pq-guard/key-proof/v1";
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    /// The only contract this guard ever calls.
    address public immutable timelock;

    address public ecdsaKey;
    IPqSigVerifier public pqVerifier;
    bytes public pqPublicKey;
    uint256 public nonce;
    /// keccak256(pqPublicKey) => ever installed. Keys are never reused.
    mapping(bytes32 => bool) public pqKeyUsed;

    event KeysInstalled(address indexed ecdsaKey, address indexed verifier, bytes32 indexed pqKeyHash);
    event ActionExecuted(uint256 indexed nonce, bytes32 indexed digest, bytes data);

    error NotTimelock();
    error BadTimelock();
    error BadKey();
    error KeyReused();
    error BadKeyProof();
    error Expired();
    error BadEcdsaSignature();
    error BadPqSignature();
    error CallFailed(bytes reason);

    constructor(
        address timelock_,
        address ecdsaKey_,
        IPqSigVerifier verifier_,
        bytes memory pqPublicKey_,
        bytes memory keyProof_
    ) {
        if (timelock_.code.length == 0) revert BadTimelock();
        timelock = timelock_;
        _install(ecdsaKey_, verifier_, pqPublicKey_, keyProof_);
    }

    /// @notice EIP-712 domain separator. Recomputed on every call so a chain split cannot reuse signatures.
    function domainSeparator() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    /// @notice EIP-5267: lets wallets read the domain they must sign under.
    function eip712Domain()
        external
        view
        returns (
            bytes1 fields,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,
            bytes32 salt,
            uint256[] memory extensions
        )
    {
        return (hex"0f", "ShaderPQGuard", "2", block.chainid, address(this), bytes32(0), new uint256[](0));
    }

    /// @notice The EIP-712 digest both keys sign for an action: PQGuardAction(target = timelock, data, nonce, deadline).
    function actionDigest(bytes calldata data, uint256 nonce_, uint256 deadline) public view returns (bytes32) {
        return _typed(keccak256(abi.encode(ACTION_TYPEHASH, timelock, keccak256(data), nonce_, deadline)));
    }

    /// @notice The EIP-712 digest a new PQ key signs to prove its holder has it.
    function keyProofDigest(address ecdsaKey_, bytes memory pqPublicKey_, address verifier_)
        public
        view
        returns (bytes32)
    {
        return _typed(keccak256(abi.encode(KEY_PROOF_TYPEHASH, ecdsaKey_, keccak256(pqPublicKey_), verifier_)));
    }

    function _typed(bytes32 structHash) private view returns (bytes32) {
        return keccak256(abi.encodePacked(hex"1901", domainSeparator(), structHash));
    }

    /// @notice Run one call on the timelock (queue, cancel or renounce), authorised by both keys.
    function execute(bytes calldata data, uint256 deadline, bytes calldata ecdsaSig, bytes calldata pqSig)
        external
        returns (bytes memory result)
    {
        if (block.timestamp > deadline) revert Expired();
        uint256 n = nonce;
        bytes32 digest = actionDigest(data, n, deadline);
        if (_recover(digest, ecdsaSig) != ecdsaKey) revert BadEcdsaSignature();
        if (!pqVerifier.verify(pqPublicKey, ACTION_CONTEXT, abi.encodePacked(digest), pqSig)) revert BadPqSignature();
        nonce = n + 1;
        bool ok;
        (ok, result) = timelock.call(data);
        if (!ok) revert CallFailed(result);
        emit ActionExecuted(n, digest, data);
    }

    /// @notice Replace the keys and/or the PQ verifier (scheme agility). Only the timelock can call this, so a
    /// change is queued by this guard (both keys) and public for 14 days before it applies.
    function rotateKeys(
        address ecdsaKey_,
        IPqSigVerifier verifier_,
        bytes calldata pqPublicKey_,
        bytes calldata keyProof_
    ) external {
        if (msg.sender != timelock) revert NotTimelock();
        _install(ecdsaKey_, verifier_, pqPublicKey_, keyProof_);
    }

    function _install(address ecdsaKey_, IPqSigVerifier verifier_, bytes memory pqPublicKey_, bytes memory keyProof_)
        private
    {
        if (ecdsaKey_ == address(0) || address(verifier_).code.length == 0 || pqPublicKey_.length != 32) {
            revert BadKey();
        }
        bytes32 keyHash = keccak256(pqPublicKey_);
        if (pqKeyUsed[keyHash]) revert KeyReused();
        bytes32 proof = keyProofDigest(ecdsaKey_, pqPublicKey_, address(verifier_));
        if (!verifier_.verify(pqPublicKey_, KEY_PROOF_CONTEXT, abi.encodePacked(proof), keyProof_)) {
            revert BadKeyProof();
        }
        pqKeyUsed[keyHash] = true;
        ecdsaKey = ecdsaKey_;
        pqVerifier = verifier_;
        pqPublicKey = pqPublicKey_;
        emit KeysInstalled(ecdsaKey_, address(verifier_), keyHash);
    }

    /// The ECDSA key signs the EIP-712 digest (eth_signTypedData_v4), with low-s enforced (EIP-2).
    function _recover(bytes32 digest, bytes calldata sig) private pure returns (address signer) {
        if (sig.length != 65) revert BadEcdsaSignature();
        bytes32 r = bytes32(sig[0:32]);
        bytes32 s = bytes32(sig[32:64]);
        uint8 v = uint8(sig[64]);
        if (uint256(s) > HALF_N || (v != 27 && v != 28)) revert BadEcdsaSignature();
        signer = ecrecover(digest, v, r, s);
        if (signer == address(0)) revert BadEcdsaSignature();
    }
}
