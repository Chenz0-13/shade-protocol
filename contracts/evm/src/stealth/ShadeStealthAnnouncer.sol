// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC5564Announcer} from "./IERC5564Announcer.sol";
import {ShadeStealthLib} from "./ShadeStealthLib.sol";

/// @title ShadeStealthAnnouncer
/// @notice ERC-5564 announcer for schemeId 1 (secp256k1) and ERC-8441 schemeId 3 (hybrid PQ).
/// Testnet only, unaudited. Financial privacy with user-controlled disclosure.
///
/// Length constants:
/// - schemeId 1 ephemeralPubKey: 33 bytes (compressed secp256k1)
/// - schemeId 3 ephemeralPubKey: 1121 bytes (33-byte secp256k1 || 1088-byte ML-KEM-768 ciphertext)
/// metadata must be at least 1 byte; the first byte is the view tag.
contract ShadeStealthAnnouncer is IERC5564Announcer {
    error ZeroStealthAddress();

    function announce(uint256 schemeId, address stealthAddress, bytes memory ephemeralPubKey, bytes memory metadata)
        external
    {
        if (stealthAddress == address(0)) revert ZeroStealthAddress();
        ShadeStealthLib.validateAnnouncement(schemeId, ephemeralPubKey, metadata);
        emit Announcement(schemeId, stealthAddress, msg.sender, ephemeralPubKey, metadata);
    }
}
