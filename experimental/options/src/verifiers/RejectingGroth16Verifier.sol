// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IGroth16Verifier} from "../interfaces/IGroth16Verifier.sol";

/// @title RejectingGroth16Verifier
/// @notice Fail-closed placeholder used until a ceremony verification key is installed.
/// Testnet only, unaudited. A single-party development setup is not a ceremony.
/// Real funds require an MPC ceremony and an independent ZK audit.
contract RejectingGroth16Verifier is IGroth16Verifier {
    function verifyProof(uint256[2] calldata, uint256[2][2] calldata, uint256[2] calldata, uint256[] calldata)
        external
        pure
        override
        returns (bool)
    {
        return false;
    }
}
