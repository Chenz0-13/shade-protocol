// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice ERC-5564 announcer interface. Testnet only, unaudited.
interface IERC5564Announcer {
    /// @dev Emitted when sending something to a stealth address.
    event Announcement(
        uint256 indexed schemeId,
        address indexed stealthAddress,
        address indexed caller,
        bytes ephemeralPubKey,
        bytes metadata
    );

    /// @param schemeId The integer specifying the applied stealth address scheme.
    /// @param stealthAddress The computed stealth address for the recipient.
    /// @param ephemeralPubKey Ephemeral public key used by the sender.
    /// For schemeId 1 this is a 33-byte compressed secp256k1 key.
    /// For schemeId 3 this is 33-byte secp256k1 || 1088-byte ML-KEM-768 ciphertext (1121 bytes).
    /// @param metadata First byte MUST be the view tag. Optional ERC-5564 token hint may follow.
    function announce(uint256 schemeId, address stealthAddress, bytes memory ephemeralPubKey, bytes memory metadata)
        external;
}
