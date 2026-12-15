import { hkdf } from "@noble/hashes/hkdf.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { describe, expect, it } from "vitest";
import { BN128_FIELD } from "../src/core/constants.js";
import { noteAad } from "../src/core/crypto/encryption.js";
import { fieldToBe32, utf8 } from "../src/core/crypto/field.js";
import { generatePrivacyKeys, publicIdentity } from "../src/core/crypto/keys.js";
import {
  PQ_KEM_PUBLIC_KEY_BYTES,
  PQ_VIEW_KEY_INFO,
  derivePqViewingKey,
  generatePqViewingKey,
  openPq,
  pqViewingKeyFromSeed,
  sealPq,
} from "../src/core/crypto/pqEncryption.js";
import { DecryptionError } from "../src/core/errors.js";

const SALT = sha256(utf8("shade.hkdf.salt.pq.v2"));
const hex = (b: Uint8Array) => Buffer.from(b).toString("hex");

/** Every derivation a quantum attacker could run after recovering curve secrets from published public keys. */
function attackerCandidates(keys: ReturnType<typeof generatePrivacyKeys>): Uint8Array[] {
  const id = publicIdentity(keys);
  // Shor recovers these two from viewPublicKey / spendPublicKey; the rest is public already.
  const recoverable: Uint8Array[] = [
    keys.viewPrivateKey,
    keys.spendPrivateKey,
    id.viewPublicKey,
    id.spendPublicKey,
    fieldToBe32(id.ownerPub),
  ];
  const out: Uint8Array[] = [];
  for (const material of recoverable) {
    for (const info of ["shade.pq.view-key.v2", PQ_VIEW_KEY_INFO]) {
      out.push(pqViewingKeyFromSeed(hkdf(sha256, material, SALT, utf8(info), 32)).secretKey);
    }
    if (material.length === 32) out.push(pqViewingKeyFromSeed(material).secretKey);
  }
  return out;
}

describe("PQ viewing key derivation (regression: never from a curve secret)", () => {
  it("is a deterministic function of the spending key (known-answer vector)", () => {
    const k = derivePqViewingKey(123456789n);
    expect(k.publicKey.length).toBe(PQ_KEM_PUBLIC_KEY_BYTES);
    expect(hex(sha256(k.publicKey))).toBe("d2ff1f4bc7380a5d24daf5c7b0ceb537593d15182806748f61395d76fe62220f");
    expect(hex(derivePqViewingKey(123456789n).secretKey)).toBe(hex(k.secretKey));
    expect(hex(derivePqViewingKey(123456790n).publicKey)).not.toBe(hex(k.publicKey));
  });

  it("does not equal the old v2 derivation from the classical viewing secret", () => {
    const keys = generatePrivacyKeys();
    const oldV2 = pqViewingKeyFromSeed(hkdf(sha256, keys.viewPrivateKey, SALT, utf8("shade.pq.view-key.v2"), 32));
    expect(hex(derivePqViewingKey(keys.spendingKey).publicKey)).not.toBe(hex(oldV2.publicKey));
  });

  it("an attacker holding every curve secret and every public field cannot open a note", () => {
    for (let i = 0; i < 3; i++) {
      const keys = generatePrivacyKeys();
      const pq = derivePqViewingKey(keys.spendingKey);
      const aad = noteAad(42n + BigInt(i));
      const sealed = sealPq(pq.publicKey, utf8("value=5|blinding=7"), aad);
      expect(Buffer.from(openPq(pq.secretKey, sealed, aad)).toString()).toBe("value=5|blinding=7");
      for (const guess of attackerCandidates(keys)) {
        expect(hex(guess)).not.toBe(hex(pq.secretKey));
        expect(() => openPq(guess, sealed, aad)).toThrow(DecryptionError);
      }
    }
  });

  it("refuses curve scalars, zero and out-of-field values at runtime", () => {
    const keys = generatePrivacyKeys();
    expect(() => derivePqViewingKey(keys.viewPrivateKey as unknown as bigint)).toThrow(TypeError);
    expect(() => derivePqViewingKey(0n)).toThrow();
    expect(() => derivePqViewingKey(BN128_FIELD)).toThrow();
    expect(() => derivePqViewingKey(-1n)).toThrow();
  });

  it("fresh random keys are independent and seeds must be 32 bytes", () => {
    const a = generatePqViewingKey();
    const b = generatePqViewingKey();
    expect(hex(a.publicKey)).not.toBe(hex(b.publicKey));
    expect(hex(pqViewingKeyFromSeed(a.seed).publicKey)).toBe(hex(a.publicKey));
    expect(() => pqViewingKeyFromSeed(new Uint8Array(31))).toThrow();
    expect(() => pqViewingKeyFromSeed(new Uint8Array(33))).toThrow();
  });
});
