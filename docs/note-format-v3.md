# Note format v3 (hybrid post-quantum note delivery)

Testnet format. Not audited and not for mainnet.

Format v3 changes how a note opening is delivered to its recipient. The commitment, nullifier and circuits from
[note-format-v2.md](note-format-v2.md) are unchanged: v3 is the encryption envelope, not a new commitment.
Notes are delivered off-chain (relayer, dark pool, gifts); no contract stores or parses the envelope, so v3 changes no
gas cost and needs no redeploy.

Why: format 1 envelopes use secp256k1 ECDH. Anyone who stores them today can read them once a quantum computer can
solve discrete logs ("harvest now, decrypt later"). Format 3 uses X-Wing, so a stored note stays private while either
ML-KEM-768 or X25519 holds.

## Envelope

```
offset  size   field
0       1      version = 0x03
1       1      scheme  = 0x01  (X-Wing, HKDF-SHA-256, AES-256-GCM)
2       16     tag     detection tag
18      1120   X-Wing ciphertext (ML-KEM-768 ciphertext 1088 || X25519 ephemeral 32)
1138    12     AES-GCM IV
1150    16     AES-GCM tag
1166    n      ciphertext of the note plaintext (same encoding as format 1)
```

Fixed overhead: 1,166 bytes. Format 1 overhead is 62 bytes (0x01, 33-byte point, IV, tag), so v3 adds 1,104 bytes
per note. Unknown versions or schemes are rejected, not guessed.

Derivation, with `ss` the X-Wing shared secret and `ct` the X-Wing ciphertext:

```
salt = SHA-256("shade.note.v3.salt")
tag  = HKDF-SHA-256(ss, salt, "shade.note.v3.tag|" || ct, 16)
key  = HKDF-SHA-256(ss, salt, "shade.note.v3.key|" || ct, 32)
aad  = header (bytes 0..17) || noteAad(commitment)
```

The header is inside the AAD, so changing the version, scheme or tag breaks decryption. The commitment is inside the
AAD, so an envelope cannot be moved to another note.

## Recipient detection

Format 1 used an additive stealth point (the `stealthAddress` field) to let a recipient recognise its notes. Format 3
drops the curve point, because it would be quantum-breakable too. The recipient decapsulates, recomputes the tag and
compares it in constant time; only a match goes on to decrypt. A mismatch means "not addressed to me"
(`NotAddressedError`); a match that then fails AES-GCM means tampering (`DecryptionError`).

For interface compatibility the `stealthAddress` field of an `OutgoingNote` holds the tag in hex for v3 notes,
`ephemeralPublicKey` is empty, and `format` says which envelope was used. `readNote` checks the field matches the
header tag.

Tags are fresh per note (new encapsulation each time), so two notes to the same recipient are not linkable by tag.

## Keys and addresses

- PQ viewing key: `derivePqViewingKey(spendingKey)` in `src/core/crypto/pqKeys.ts`, HKDF from the ZK spending key with
  info `shade.pq.view-key.v3`. Never from a curve secret, whose public key is published. Existing vaults need no
  migration: the key is recomputed when the vault is unlocked. `generatePqViewingKey()` gives a random key instead.
- Public key: 1,216 bytes (ML-KEM-768 encapsulation key 1,184 || X25519 32).
- Shielded address v2 adds `q`, the base64url PQ public key. v1 addresses still parse and have no PQ key.

## Sending policy

| Recipient | `format` = "auto" (default) | `format` = 3 | `format` = 1 |
| --- | --- | --- | --- |
| Has a PQ viewing key (address v2, new identities) | v3 | v3 | v1 |
| No PQ viewing key (address v1, older identities) | v1 | error | v1 |

"auto" keeps old addresses working. It is a downgrade path: a sender who needs PQ protection must pass `format: 3`
and get an error rather than a format 1 note. Reading accepts both formats by version byte.

Gifts follow the same rule: a v2 address gets a `gift3` (0x03 0x01 || X-Wing ct || IV || tag || ciphertext, AAD
`"shade.gift.v3|" || header`, Web Crypto AES-GCM in the browser), a v1 address gets `gift1`. Both open in the app.

## Not covered by v3

- Regulator disclosures and dark-pool order sealing are not note delivery and still use their existing schemes.
- The 0x02 blob in `pqEncryption.ts` was a prototype that was never delivered; it stays for reference.
- Proofs on Solana and NEAR remain Groth16 (not post-quantum), labelled as such.

## Measurements

From `tests/noteV3.measure.test.ts` on the build box (Node, noble, one thread, 100 notes, three runs):

| | format 1 | format 3 |
| --- | --- | --- |
| Envelope for a typical note (about 209-byte plaintext) | 270-272 bytes | 1,375-1,376 bytes |
| Envelope + ephemeral key + stealth/tag field | 336-338 bytes | 1,391-1,392 bytes |
| Scan cost per note not addressed to you | 2.8-3.1 ms (stealth point check) | 1.8-1.9 ms (X-Wing decaps + tag) |
| Address public-key material | 66 bytes | +1,216 bytes (q) |

Scanning is the cost every wallet pays for every note it sees. In this JavaScript build v3 is not slower than the
secp256k1 stealth check. Numbers vary by machine; the test only asserts a loose bound.

## Test vectors

- `tests/pqKat.test.ts`: ML-KEM-768 vectors from NIST ACVP-Server (FIPS 203 keyGen and encapDecap, including
  encapsulation-key and decapsulation-key checks) and the three X-Wing vectors from draft-connolly-cfrg-xwing-kem-11,
  extracted by `tools/pq/kem_fixtures.py` (source file hashes recorded in the fixtures).
- `tests/noteV3.test.ts`: envelope layout, round trip, wrong recipient, tamper in every region, wrong commitment,
  relabelled tag, unknown version and scheme, mixed v1/v3 scan, strict format 3, and a known-answer tag for X-Wing
  draft vector 0 (cross-checked with an independent HKDF in Python).
- `tests/giftV3.test.ts`: address v2, gift3 round trip, tamper, gift1 fallback.
