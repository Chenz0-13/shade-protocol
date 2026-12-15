// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Shared interfaces for the $SHADR contracts (Proof of Cover v2).
/// Interfaces marked CIRCUIT-DEPENDENT describe parts that need the v2 circuit release
/// (note-age commitment, cover_accrue, cover_redeem, shielded_transfer v2, teleport_out v2).
/// Their public-signal layouts are proposals and must be frozen together with the circuits
/// before the trusted-setup ceremony.

interface IERC20Like {
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}

interface IShadrToken is IERC20Like {
    function burn(uint256 amount) external;
}

/// Swaps a pool asset for SHADR during buyback-and-burn. The router burns whatever SHADR arrives.
interface IBuybackSwapper {
    /// @param asset address(0) for the native coin, sent as msg.value.
    /// @return shadrOut SHADR sent to recipient.
    function swapToShadr(address asset, uint256 amountIn, uint256 minShadrOut, address recipient)
        external
        payable
        returns (uint256 shadrOut);
}

/// Read side of the cover ledger used by the FeeRouter, WorkBond and CoverNoteMinter.
interface ICoverLedger {
    function isPool(address pool) external view returns (bool);
    function poolAsset(address pool) external view returns (address);
    function currentEpoch() external view returns (uint64);
    function sync(address pool) external;
    function health(address pool) external view returns (uint256 hWad);
    function poolAgeEpochs(address pool) external view returns (uint256);
    function bookCoverFee(address pool, uint256 amount) external;
    function accrueEnabled(address pool) external view returns (bool);
    function isKnownEpochRoot(address pool, uint256 root) external view returns (bool);
    function consumeCredit(address pool, uint8 rail, uint256 amount) external;
    function releaseShadr(address to, uint256 amount) external;
}

interface IFeeRouter {
    function releaseCover(address pool, address to, uint256 amount) external;
    function expireCover(address pool, uint256 amount) external;
    function workFees(address pool, uint64 epoch) external view returns (uint256);
    function payWork(address pool, address to, uint256 amount) external;
    function expireWork(address pool, uint256 amount) external;
}

/// Minimal view of a shielded pool used to check relayer liveness challenges.
interface INullifierView {
    function nullifiers(uint256 nullifier) external view returns (bool);
}

/// CIRCUIT-DEPENDENT. Groth16/PLONK verifier adapter for cover_accrue and cover_redeem.
/// Adapters wrap the snarkjs fixed-size verifier; the proof bytes are abi.encode(pA, pB, pC).
interface ICoverProofVerifier {
    function verify(bytes calldata proof, uint256[] calldata pubSignals) external view returns (bool);
}

/// CIRCUIT-DEPENDENT. Implemented by ShadePool v2. Inserts fixed-denomination cover notes.
/// The redeem circuit proves each commitment opens to (denomination, asset tag, since = week).
/// The pool receives exactly commitments.length * denomination of backing with the call.
interface IShieldedNoteMint {
    function mintCoverNotes(uint256[] calldata commitments, uint256 denomination) external payable;
}

/// Pool-side hooks ShadePool v2 must call. Listed here so the pool and circuits can be built against it.
/// CIRCUIT-DEPENDENT on the pool side only (protocolFee public signal); the ledger side is live.
interface ICoverReporter {
    function onDeposit(uint256 value) external;
    function onWithdraw(uint256 value) external;
}
