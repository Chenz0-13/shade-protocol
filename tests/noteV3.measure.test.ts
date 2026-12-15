/* eslint-disable no-console -- this file exists to print measurements for docs/note-format-v3.md */
import { describe, expect, it } from "vitest";
import { generatePrivacyKeys, publicIdentity } from "../src/core/crypto/keys.js";
import { detectNoteV3 } from "../src/core/crypto/noteV3.js";
import { recognizeStealthAddress } from "../src/core/crypto/stealth.js";
import { buildOutgoingNote, type OutgoingNote } from "../src/core/notes/outgoing.js";
import { encodeNotePlaintext } from "../src/core/pool/plaintext.js";

// Measurements for docs/note-format-v3.md. Bounds are loose so slow CI boxes stay green; the numbers are logged.
const N = 100;
const alice = generatePrivacyKeys();
const bob = generatePrivacyKeys();

function perNote(fn: (n: OutgoingNote) => unknown, notes: OutgoingNote[]): number {
  const t = performance.now();
  for (const n of notes) fn(n);
  return (performance.now() - t) / notes.length;
}

describe("note format v3 measurements", () => {
  it("ciphertext size and non-recipient scan cost, v1 vs v3", () => {
    const mk = (format: 1 | 3) =>
      Array.from({ length: N }, (_, i) =>
        buildOutgoingNote({ value: BigInt(i + 1), assetId: 1n, recipient: publicIdentity(alice), memo: "", chainHome: 46630n, format }),
      );
    const v1 = mk(1);
    const v3 = mk(3);
    const v1Bytes = v1[0]!.encryptedValue.length + v1[0]!.ephemeralPublicKey.length + v1[0]!.stealthAddress.length / 2;
    const v3Bytes = v3[0]!.encryptedValue.length + v3[0]!.ephemeralPublicKey.length + v3[0]!.stealthAddress.length / 2;
    // Bob scans notes that are not his: the common case for any wallet.
    perNote((n) => detectNoteV3(bob.pqViewSecretKey, n.encryptedValue), v3.slice(0, 10)); // warm-up
    const v3Scan = perNote((n) => detectNoteV3(bob.pqViewSecretKey, n.encryptedValue), v3);
    const v1Scan = perNote(
      (n) => recognizeStealthAddress(bob.viewPrivateKey, bob.spendPublicKey, n.ephemeralPublicKey, Buffer.from(n.stealthAddress, "hex")),
      v1,
    );
    console.log(
      `MEASURE note bytes (blob + ephemeral key + stealth/tag field): v1=${v1Bytes} v3=${v3Bytes} blob v1=${v1[0]!.encryptedValue.length} v3=${v3[0]!.encryptedValue.length}`,
    );
    console.log(`MEASURE scan per non-recipient note (ms, N=${N}): v1=${v1Scan.toFixed(3)} v3=${v3Scan.toFixed(3)} ratio=${(v3Scan / v1Scan).toFixed(1)}x`);
    console.log(`MEASURE PQ viewing public key bytes: ${alice.pqViewPublicKey.length}`);
    // Plaintext length varies by a byte or two with the random blinding/rho, so compare overheads.
    const overhead = (n: OutgoingNote) =>
      n.encryptedValue.length - encodeNotePlaintext({ value: n.value, blinding: n.blinding, rho: n.rho, assetId: 1n, memo: "" }).length;
    expect(v1.every((n) => overhead(n) === 62)).toBe(true);
    expect(v3.every((n) => overhead(n) === 1166)).toBe(true);
    expect(v3Scan).toBeLessThan(50);
  });
});
