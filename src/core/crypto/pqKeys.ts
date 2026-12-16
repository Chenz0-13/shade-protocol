import { hkdf } from "@noble/hashes/hkdf.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { BN128_FIELD } from "../constants.js";
import { fieldToBe32, utf8 } from "./field.js";

/**
 * PQ viewing keys (X-Wing: ML-KEM-768 + X25519). Kept free of Node built-ins so the browser app can derive the
 * same key from the vault's spending key; the Node-side encryption lives in noteV3.ts and pqEncryption.ts.
 */
export const PQ_KEM_PUBLIC_KEY_BYTES = 1216;
export const PQ_KEM_CIPHERTEXT_BYTES = 1120;
const SALT = sha256(utf8("shade.hkdf.salt.pq.v2"));
/** v3: the input is the spending key, not the classical viewing secret (which v2 used and which is not PQ-safe). */
export const PQ_VIEW_KEY_INFO = "shade.pq.view-key.v3";

export interface PqKeyPair {
  /** 32-byte X-Wing seed. Never publish. */
  secretKey: Uint8Array;
  /** 1,216 bytes: ML-KEM-768 encapsulation key (1,184) || X25519 public key (32). Published in the shielded address. */
  publicKey: Uint8Array;
}

/**
 * PQ viewing key from the ZK spending key.
 *
 * The spending key is a field element whose only public image is ownerPub = Poseidon(domain, spendingKey), a hash.
 * A quantum computer cannot invert that, so it cannot recompute this key. HKDF is one-way, so handing the PQ viewing
 * secret to an auditor does not reveal the spending key.
 *
 * Never derive this key from a curve secret (viewPrivateKey, spendPrivateKey, a wallet signature): their public keys
 * are published, Shor's algorithm recovers the secret from them, and the "post-quantum" key would fall with it.
 * The parameter type is a bigint on purpose so a curve scalar (Uint8Array) cannot be passed by mistake.
 */
export function derivePqViewingKey(spendingKey: bigint): PqKeyPair {
  if (typeof spendingKey !== "bigint") throw new TypeError("spending key must be a field element (bigint)");
  if (spendingKey <= 0n || spendingKey >= BN128_FIELD) throw new Error("spending key is not a non-zero field element");
  const seed = hkdf(sha256, fieldToBe32(spendingKey), SALT, utf8(PQ_VIEW_KEY_INFO), 32);
  return pqViewingKeyFromSeed(seed);
}

/** A fresh PQ viewing key from 32 random bytes. Store the seed with the wallet's other secrets (encrypted vault). */
export function generatePqViewingKey(): PqKeyPair & { seed: Uint8Array } {
  const seed = new Uint8Array(32);
  globalThis.crypto.getRandomValues(seed);
  return { ...pqViewingKeyFromSeed(seed), seed };
}

/**
 * X-Wing key pair from a 32-byte seed that is itself secret and has no public counterpart (random, or the HKDF
 * output above). Do not feed it bytes of any key whose public half is published.
 */
export function pqViewingKeyFromSeed(seed: Uint8Array): PqKeyPair {
  if (!(seed instanceof Uint8Array) || seed.length !== 32) throw new Error("PQ seed must be exactly 32 bytes");
  const keys = ml_kem768_x25519.keygen(seed);
  return { secretKey: keys.secretKey, publicKey: keys.publicKey };
}
