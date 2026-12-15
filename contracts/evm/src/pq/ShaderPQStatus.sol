// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IPQStatusTimelock {
    function proposer() external view returns (address);
    function isOssified() external view returns (bool);
}

interface IPQStatusGuard {
    function timelock() external view returns (address);
    function pqVerifier() external view returns (address);
    function pqPublicKey() external view returns (bytes memory);
    function nonce() external view returns (uint256);
}

/// @title ShaderPQStatus
/// @notice One read anyone can make to see Shader's post-quantum posture, in the spirit of Mortise's QuantumCheck
/// but pinned to Shader's own contracts. Fields that can be checked on chain are checked; fields that are fixed
/// facts of the current deployment are constants and say "false" honestly until a later version changes them.
contract ShaderPQStatus {
    struct Report {
        /// The timelock's proposer is the PQ guard, the guard points back at this timelock, its verifier's code hash
        /// is the approved one and it holds a 32-byte SLH-DSA key. (Or governance is ossified: nobody can change it.)
        bool governancePQLocked;
        bool governanceOssified;
        bool guardIsProposer;
        bool verifierApproved;
        /// Groth16 over BN254: a large quantum computer could forge proofs. False until a hash-based verifier ships.
        bool proofSystemPQ;
        /// WorkBond relayer/attestor statements use ECDSA (ecrecover). False until the hybrid challenge path ships.
        bool operatorSignaturesPQ;
        uint256 guardNonce;
    }

    IPQStatusTimelock public immutable timelock;
    address public immutable guard;
    bytes32 public immutable approvedVerifierCodehash;

    constructor(address timelock_, address guard_, bytes32 approvedVerifierCodehash_) {
        timelock = IPQStatusTimelock(timelock_);
        guard = guard_;
        approvedVerifierCodehash = approvedVerifierCodehash_;
    }

    function report() public view returns (Report memory r) {
        r.governanceOssified = timelock.isOssified();
        r.guardIsProposer = timelock.proposer() == guard;
        if (guard.code.length != 0) {
            IPQStatusGuard g = IPQStatusGuard(guard);
            r.verifierApproved = g.pqVerifier().codehash == approvedVerifierCodehash;
            r.guardNonce = g.nonce();
            r.governancePQLocked = r.guardIsProposer && g.timelock() == address(timelock) && r.verifierApproved
                && g.pqPublicKey().length == 32;
        }
        if (r.governanceOssified) r.governancePQLocked = true;
        r.proofSystemPQ = false;
        r.operatorSignaturesPQ = false;
    }

    /// @notice The single yes/no: can a quantum attacker who breaks ECDSA take over Shader's governance?
    /// true means no.
    function isGovernancePQLocked() external view returns (bool) {
        return report().governancePQLocked;
    }
}
