import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { hkdf } from "@noble/hashes/hkdf.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { DecryptionError } from "../errors.js";
import { utf8 } from "./field.js";

/**
 * Post-quantum hybrid note encryption ("harvest now, decrypt later" protection).
 *
 * KEM: X-Wing (draft-connolly-cfrg-xwing-kem): ML-KEM-768 (FIPS 203) combined with X25519. The shared secret stays
 * safe while EITHER part holds, so it is never weaker than today's curve-only ECDH, and a future quantum computer
 * that breaks X25519/secp256k1 still has to break ML-KEM-768 to read a stored note.
 * Then HKDF-SHA-256 -> AES-256-GCM, the same AEAD and AAD binding as v1 (encryption.ts).
 *
 * Wire format v2: 0x02 || kemCiphertext (1120) || iv (12) || tag (16) || ciphertext.
 * Overhead versus v1 (0x01 || 33-byte secp256k1 point || iv || tag): +1,087 bytes per note.
 * UNAUDITED prototype; not wired into note delivery yet.
 */
export const PQ_SEAL_VERSION = 2;
export const PQ_KEM_PUBLIC_KEY_BYTES = 1216;
export const PQ_KEM_CIPHERTEXT_BYTES = 1120;
const SALT = sha256(utf8("shade.hkdf.salt.pq.v2"));

export interface PqKeyPair {
  /** 32-byte X-Wing seed. Never publish. */
  secretKey: Uint8Array;
  /** 1,216 bytes: ML-KEM-768 encapsulation key (1,184) || X25519 public key (32). Published in the shielded address. */
  publicKey: Uint8Array;
}

/**
 * Derive the PQ viewing key from the wallet's existing viewing secret, so no new backup phrase is needed.
 * One-way (HKDF), so learning the classical viewing public key reveals nothing about it.
 */
export function derivePqViewingKey(viewingSecret: Uint8Array): PqKeyPair {
  if (viewingSecret.length < 32) throw new Error("viewing secret must be at least 32 bytes");
  const seed = hkdf(sha256, viewingSecret, SALT, utf8("shade.pq.view-key.v2"), 32);
  const keys = ml_kem768_x25519.keygen(seed);
  return { secretKey: keys.secretKey, publicKey: keys.publicKey };
}

function noteKey(sharedSecret: Uint8Array, kemCiphertext: Uint8Array): Uint8Array {
  return hkdf(sha256, sharedSecret, SALT, Buffer.concat([utf8("shade.note.enc.pq.v2|"), Buffer.from(kemCiphertext)]), 32);
}

/** Encrypt a note's plaintext to a recipient's PQ viewing public key. aad should be noteAad(commitment). */
export function sealPq(recipientPublicKey: Uint8Array, plaintext: Uint8Array, aad: Uint8Array): Uint8Array {
  if (recipientPublicKey.length !== PQ_KEM_PUBLIC_KEY_BYTES) throw new Error("bad PQ public key length");
  const { cipherText, sharedSecret } = ml_kem768_x25519.encapsulate(recipientPublicKey);
  const key = noteKey(sharedSecret, cipherText);
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", Buffer.from(key), iv);
  cipher.setAAD(Buffer.from(aad));
  const ciphertext = Buffer.concat([cipher.update(Buffer.from(plaintext)), cipher.final()]);
  return Buffer.concat([Buffer.from([PQ_SEAL_VERSION]), Buffer.from(cipherText), iv, cipher.getAuthTag(), ciphertext]);
}

/** Decrypt a v2 blob. Throws DecryptionError on any mismatch (wrong key, tampering, wrong commitment). */
export function openPq(secretKey: Uint8Array, sealed: Uint8Array, aad: Uint8Array): Uint8Array {
  const head = 1 + PQ_KEM_CIPHERTEXT_BYTES;
  if (sealed.length < head + 12 + 16 || sealed[0] !== PQ_SEAL_VERSION) throw new DecryptionError();
  const kemCiphertext = sealed.subarray(1, head);
  const iv = sealed.subarray(head, head + 12);
  const tag = sealed.subarray(head + 12, head + 28);
  const body = sealed.subarray(head + 28);
  try {
    const shared = ml_kem768_x25519.decapsulate(kemCiphertext, secretKey);
    const decipher = createDecipheriv("aes-256-gcm", Buffer.from(noteKey(shared, kemCiphertext)), Buffer.from(iv));
    decipher.setAAD(Buffer.from(aad));
    decipher.setAuthTag(Buffer.from(tag));
    return Buffer.concat([decipher.update(Buffer.from(body)), decipher.final()]);
  } catch {
    throw new DecryptionError();
  }
}
