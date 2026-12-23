// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC5564Announcer} from "./IERC5564Announcer.sol";
import {ShadeStealthLib} from "./ShadeStealthLib.sol";
import {ShadeStealthVault} from "./ShadeStealthVault.sol";
import {ShadePoolV2} from "../pq/pool/ShadePoolV2.sol";

/// @title ShadeStealthWithdraw
/// @notice Additive stealth withdrawal path for ShadePoolV2. Core ShadePoolV2, PoolRecordHasher and the
/// STARK circuit are unchanged. Testnet only, unaudited.
///
/// Core ShadePoolV2 binds `keccak256(chainid, pool, recipient, relayer, fee)` into the withdrawal ext.
/// This wrapper sets `recipient` to a CREATE2 vault whose address commits to:
///   stealthAddress, schemeId, keccak256(ephemeralPubKey), keccak256(metadata), pool, relayer, fee, nullifier.
/// A relayer who tampers with the stealth recipient, ephemeral key or view-tag metadata changes the vault
/// address, so the Core proof binding fails. After the pool pays the vault, this contract deploys the vault
/// if needed, forwards the asset to the stealth address, and emits the ERC-5564 Announcement in the same tx.
contract ShadeStealthWithdraw {
    uint256 public constant RECORD_BYTES = 53;
    uint256 public constant WITHDRAW_BYTES = 56;

    IERC5564Announcer public immutable announcer;
    bytes32 public immutable vaultInitCodeHash;

    uint256 private entered = 1;

    event StealthWithdrawal(
        address indexed pool,
        address indexed vault,
        address indexed stealthAddress,
        uint256 schemeId,
        uint256 value
    );

    error Reentrancy();
    error BadBatch();
    error PayoutCountMismatch();
    error StealthBindingMismatch(uint256 index);
    error ZeroAddress();
    error ZeroStealthAddress();

    struct StealthPayout {
        uint256 schemeId;
        address stealthAddress;
        bytes ephemeralPubKey;
        bytes metadata;
    }

    modifier nonReentrant() {
        if (entered != 1) revert Reentrancy();
        entered = 2;
        _;
        entered = 1;
    }

    constructor(address announcer_) {
        if (announcer_ == address(0)) revert ZeroAddress();
        announcer = IERC5564Announcer(announcer_);
        vaultInitCodeHash = keccak256(type(ShadeStealthVault).creationCode);
    }

    /// Extended external-data hash. Core ShadePoolV2 still hashes only recipient, relayer and fee.
    /// The vault address below commits to this hash, so the Core ext transitively binds the stealth fields.
    function stealthExtDataHash(
        address pool,
        address stealthAddress,
        address relayer,
        uint128 fee,
        uint256 schemeId,
        bytes32 ephemeralHash,
        bytes32 metadataHash,
        uint256 nf
    ) public view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                block.chainid, pool, stealthAddress, relayer, fee, schemeId, ephemeralHash, metadataHash, nf
            )
        );
    }

    function predictVault(
        address pool,
        address stealthAddress,
        address relayer,
        uint128 fee,
        uint256 schemeId,
        bytes calldata ephemeralPubKey,
        bytes calldata metadata,
        uint256 nf
    ) public view returns (address) {
        bytes32 salt = stealthExtDataHash(
            pool,
            stealthAddress,
            relayer,
            fee,
            schemeId,
            keccak256(ephemeralPubKey),
            keccak256(metadata),
            nf
        );
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, vaultInitCodeHash))))
        );
    }

    /// Submit a ShadePoolV2 batch whose withdrawal recipients are the predicted vaults, then deliver and announce.
    function withdrawStealth(
        ShadePoolV2 pool,
        bytes calldata proof,
        uint256[8] calldata newRoot,
        bytes calldata recs,
        bytes calldata wds,
        StealthPayout[] calldata payouts
    ) external nonReentrant {
        if (address(pool) == address(0)) revert ZeroAddress();
        if (recs.length % RECORD_BYTES != 0) revert BadBatch();
        uint256 n = recs.length / RECORD_BYTES;
        uint256 w = 0;
        for (uint256 j = 0; j < n; j++) {
            if (uint8(recs[j * RECORD_BYTES]) == 0) w++;
        }
        if (w != payouts.length) revert PayoutCountMismatch();
        if (wds.length != w * WITHDRAW_BYTES) revert BadBatch();

        address[] memory vaults = new address[](w);
        uint256 wi = 0;
        for (uint256 j = 0; j < n; j++) {
            uint256 o = j * RECORD_BYTES;
            if (uint8(recs[o]) != 0) continue;
            StealthPayout calldata p = payouts[wi];
            if (p.stealthAddress == address(0)) revert ZeroStealthAddress();
            ShadeStealthLib.validateAnnouncement(p.schemeId, p.ephemeralPubKey, p.metadata);

            uint256 q = wi * WITHDRAW_BYTES;
            address recipient = address(bytes20(wds[q:q + 20]));
            address relayer = address(bytes20(wds[q + 20:q + 40]));
            uint128 fee = uint128(bytes16(wds[q + 40:q + 56]));
            uint256 nf = uint256(uint128(bytes16(recs[o + 5:o + 21])));
            address vault = predictVault(
                address(pool), p.stealthAddress, relayer, fee, p.schemeId, p.ephemeralPubKey, p.metadata, nf
            );
            if (recipient != vault) revert StealthBindingMismatch(wi);
            vaults[wi] = vault;
            wi++;
        }

        pool.submitBatch(proof, newRoot, recs, wds);

        wi = 0;
        for (uint256 j = 0; j < n; j++) {
            uint256 o = j * RECORD_BYTES;
            if (uint8(recs[o]) != 0) continue;
            StealthPayout calldata p = payouts[wi];
            address vault = vaults[wi];
            if (vault.code.length == 0) {
                uint256 q = wi * WITHDRAW_BYTES;
                address relayer = address(bytes20(wds[q + 20:q + 40]));
                uint128 fee = uint128(bytes16(wds[q + 40:q + 56]));
                uint256 nf = uint256(uint128(bytes16(recs[o + 5:o + 21])));
                bytes32 salt = stealthExtDataHash(
                    address(pool),
                    p.stealthAddress,
                    relayer,
                    fee,
                    p.schemeId,
                    keccak256(p.ephemeralPubKey),
                    keccak256(p.metadata),
                    nf
                );
                address deployed = address(new ShadeStealthVault{salt: salt}());
                if (deployed != vault) revert StealthBindingMismatch(wi);
            }
            uint256 beforeBal = _assetBalance(pool, p.stealthAddress);
            ShadeStealthVault(payable(vault)).deliver(pool, p.stealthAddress);
            uint256 received = _assetBalance(pool, p.stealthAddress) - beforeBal;
            announcer.announce(p.schemeId, p.stealthAddress, p.ephemeralPubKey, p.metadata);
            emit StealthWithdrawal(address(pool), vault, p.stealthAddress, p.schemeId, received);
            wi++;
        }
    }

    function _assetBalance(ShadePoolV2 pool, address who) internal view returns (uint256) {
        address asset = pool.asset();
        if (asset == address(0)) return who.balance;
        bool ok;
        uint256 size;
        uint256 bal;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, 0x70a0823100000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), who)
            let out := add(p, 64)
            mstore(0x40, add(out, 32))
            ok := staticcall(gas(), asset, p, 36, out, 32)
            size := returndatasize()
            bal := mload(out)
        }
        if (!ok || size < 32) return 0;
        return bal;
    }
}
