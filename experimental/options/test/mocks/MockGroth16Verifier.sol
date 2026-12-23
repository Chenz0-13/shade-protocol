// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IGroth16Verifier} from "../../src/interfaces/IGroth16Verifier.sol";

/// @notice Test verifier. Accepts every proof unless `pA[0] == 1`.
/// Testnet only, unaudited. Not a ceremony verifier.
contract MockGroth16Verifier is IGroth16Verifier {
    function verifyProof(uint256[2] calldata pA, uint256[2][2] calldata, uint256[2] calldata, uint256[] calldata)
        external
        pure
        override
        returns (bool)
    {
        return pA[0] != 1;
    }
}
