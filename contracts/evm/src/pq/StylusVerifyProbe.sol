// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title StylusVerifyProbe
/// @notice Testnet measurement helper: forwards raw calldata to a verifier and reports the gas the call used.
/// @dev The reported figure includes the CALL itself and copying the proof into memory (EVM memory expansion);
///      it excludes the outer transaction's intrinsic and calldata gas. No state, no privileges.
contract StylusVerifyProbe {
    function probe(address verifier, bytes calldata proof) external returns (bool ok, uint256 used, bytes memory ret) {
        uint256 g = gasleft();
        (ok, ret) = verifier.call(proof);
        used = g - gasleft();
    }
}
