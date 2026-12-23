// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ShadeStealthLib
/// @notice Length and prefix checks for ERC-5564 schemeId 1 and ERC-8441 schemeId 3.
/// Testnet only, unaudited.
library ShadeStealthLib {
    uint256 internal constant SCHEME_SECP256K1 = 1;
    uint256 internal constant SCHEME_HYBRID_PQ = 3;

    /// Compressed secp256k1 ephemeral public key.
    uint256 internal constant EPH_LEN_SCHEME_1 = 33;
    /// ERC-8441: 33-byte secp256k1 ephemeral key || 1088-byte ML-KEM-768 ciphertext.
    uint256 internal constant EPH_LEN_SCHEME_3 = 1121;
    uint256 internal constant MLKEM768_CT_LEN = 1088;
    uint256 internal constant MLKEM768_EK_LEN = 1184;

    /// schemeId 1 stealth meta-address: spendingPubKey (33) || viewingPubKey (33).
    uint256 internal constant META_LEN_SCHEME_1 = 66;
    /// schemeId 3 stealth meta-address: spending_pk (33) || viewing_pk_ec (33) || ek (1184).
    uint256 internal constant META_LEN_SCHEME_3 = 1250;

    error UnsupportedScheme(uint256 schemeId);
    error BadEphemeralLength(uint256 schemeId, uint256 length);
    error BadEphemeralPrefix();
    error EmptyMetadata();
    error BadMetaAddressLength(uint256 schemeId, uint256 length);
    error BadMetaAddressPrefix();

    function isCompressedPrefix(bytes1 tag) internal pure returns (bool) {
        return tag == 0x02 || tag == 0x03;
    }

    function validateAnnouncement(uint256 schemeId, bytes memory ephemeralPubKey, bytes memory metadata)
        internal
        pure
    {
        if (metadata.length == 0) revert EmptyMetadata();
        if (schemeId == SCHEME_SECP256K1) {
            if (ephemeralPubKey.length != EPH_LEN_SCHEME_1) {
                revert BadEphemeralLength(schemeId, ephemeralPubKey.length);
            }
            if (!isCompressedPrefix(ephemeralPubKey[0])) revert BadEphemeralPrefix();
            return;
        }
        if (schemeId == SCHEME_HYBRID_PQ) {
            if (ephemeralPubKey.length != EPH_LEN_SCHEME_3) {
                revert BadEphemeralLength(schemeId, ephemeralPubKey.length);
            }
            if (!isCompressedPrefix(ephemeralPubKey[0])) revert BadEphemeralPrefix();
            return;
        }
        revert UnsupportedScheme(schemeId);
    }

    /// Empty meta-address clears a registration (ERC-8441 section 2.3).
    function validateMetaAddress(uint256 schemeId, bytes memory stealthMetaAddress) internal pure {
        if (schemeId != SCHEME_SECP256K1 && schemeId != SCHEME_HYBRID_PQ) revert UnsupportedScheme(schemeId);
        if (stealthMetaAddress.length == 0) return;
        if (schemeId == SCHEME_SECP256K1) {
            if (stealthMetaAddress.length != META_LEN_SCHEME_1) {
                revert BadMetaAddressLength(schemeId, stealthMetaAddress.length);
            }
            if (!isCompressedPrefix(stealthMetaAddress[0]) || !isCompressedPrefix(stealthMetaAddress[33])) {
                revert BadMetaAddressPrefix();
            }
            return;
        }
        if (stealthMetaAddress.length != META_LEN_SCHEME_3) {
            revert BadMetaAddressLength(schemeId, stealthMetaAddress.length);
        }
        if (!isCompressedPrefix(stealthMetaAddress[0]) || !isCompressedPrefix(stealthMetaAddress[33])) {
            revert BadMetaAddressPrefix();
        }
    }
}
