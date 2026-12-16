import { randomBytes } from "node:crypto";
import { describe, expect, it } from "vitest";
import { noteAad } from "../src/core/crypto/encryption.js";
import {
  PQ_KEM_CIPHERTEXT_BYTES,
  PQ_KEM_PUBLIC_KEY_BYTES,
  derivePqViewingKey,
  openPq,
  sealPq,
} from "../src/core/crypto/pqEncryption.js";
import { DecryptionError } from "../src/core/errors.js";

describe("post-quantum hybrid note encryption (X-Wing: ML-KEM-768 + X25519)", () => {
  const alice = derivePqViewingKey(new Uint8Array(32).fill(7));
  const bob = derivePqViewingKey(new Uint8Array(32).fill(9));
  const aad = noteAad(123456789n);
  const note = new TextEncoder().encode("asset=1|value=1000|r=42|memo=hello");

  it("round-trips and has the documented sizes", () => {
    expect(alice.publicKey.length).toBe(PQ_KEM_PUBLIC_KEY_BYTES);
    const sealed = sealPq(alice.publicKey, note, aad);
    expect(sealed.length).toBe(1 + PQ_KEM_CIPHERTEXT_BYTES + 12 + 16 + note.length);
    expect(Buffer.from(openPq(alice.secretKey, sealed, aad))).toEqual(Buffer.from(note));
  });

  it("derives the same key from the same viewing secret, a different one otherwise", () => {
    expect(Buffer.from(derivePqViewingKey(new Uint8Array(32).fill(7)).publicKey)).toEqual(Buffer.from(alice.publicKey));
    expect(Buffer.from(bob.publicKey)).not.toEqual(Buffer.from(alice.publicKey));
  });

  it("is randomized: two seals of the same note differ", () => {
    expect(Buffer.from(sealPq(alice.publicKey, note, aad))).not.toEqual(Buffer.from(sealPq(alice.publicKey, note, aad)));
  });

  it("refuses the wrong key, another commitment and any tampering", () => {
    const sealed = sealPq(alice.publicKey, note, aad);
    expect(() => openPq(bob.secretKey, sealed, aad)).toThrow(DecryptionError);
    expect(() => openPq(alice.secretKey, sealed, noteAad(987654321n))).toThrow(DecryptionError);
    for (const at of [0, 5, 600, 1120, 1125, 1140, sealed.length - 1]) {
      const bad = Uint8Array.from(sealed);
      bad[at] ^= 0x01;
      expect(() => openPq(alice.secretKey, bad, aad)).toThrow(DecryptionError);
    }
    expect(() => openPq(alice.secretKey, sealed.subarray(0, 100), aad)).toThrow(DecryptionError);
  });

  it("handles empty and large notes", () => {
    for (const pt of [new Uint8Array(0), randomBytes(4096)]) {
      expect(Buffer.from(openPq(alice.secretKey, sealPq(alice.publicKey, pt, aad), aad))).toEqual(Buffer.from(pt));
    }
  });
});
