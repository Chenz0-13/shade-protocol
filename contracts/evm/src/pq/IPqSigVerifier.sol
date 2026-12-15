// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice A stateless post-quantum signature verifier. It must read no storage and keep no state, so swapping
/// one in (through the 14-day timelock) can never change anything except which signatures are accepted.
interface IPqSigVerifier {
    /// FIPS 205 "pure" slh_verify: M' = 0x00 || len(ctx) || ctx || message.
    function verify(bytes calldata publicKey, bytes calldata context, bytes calldata message, bytes calldata signature)
        external
        view
        returns (bool);
}
