import { secp256k1 } from "@noble/curves/secp256k1.js";
import { randomNonZeroField } from "./field.js";
import { ownerAddress } from "./note.js";
import { derivePqViewingKey } from "./pqEncryption.js";

export interface PrivacyKeys {
  /** ZK spending key. A field element, not a curve scalar. */
  spendingKey: bigint;
  /** Poseidon(domain, spendingKey). Safe to publish. The view key cannot derive it. */
  ownerPub: bigint;
  /** ECDH key used to recognize stealth addresses and decrypt note payloads. */
  viewPrivateKey: Uint8Array;
  viewPublicKey: Uint8Array;
  /** Curve key used only for the one-time stealth point. Distinct from spendingKey. */
  spendPrivateKey: Uint8Array;
  spendPublicKey: Uint8Array;
  /** X-Wing (ML-KEM-768 + X25519) viewing secret for note format v3. Derived from spendingKey, never stored apart. */
  pqViewSecretKey: Uint8Array;
  /** 1,216-byte X-Wing public key. Published in the shielded address (v2) so senders can use note format v3. */
  pqViewPublicKey: Uint8Array;
}

export interface PublicIdentity {
  ownerPub: bigint;
  viewPublicKey: Uint8Array;
  spendPublicKey: Uint8Array;
  /** Present for identities that can receive note format v3. Older addresses do not carry it. */
  pqViewPublicKey?: Uint8Array;
}

/** Adds the PQ viewing key pair, which is a pure function of the spending key. */
export function withPqKeys(keys: Omit<PrivacyKeys, "pqViewSecretKey" | "pqViewPublicKey">): PrivacyKeys {
  const pq = derivePqViewingKey(keys.spendingKey);
  return { ...keys, pqViewSecretKey: pq.secretKey, pqViewPublicKey: pq.publicKey };
}

export function generatePrivacyKeys(): PrivacyKeys {
  const spendingKey = randomNonZeroField();
  const viewPrivateKey = secp256k1.utils.randomSecretKey();
  const spendPrivateKey = secp256k1.utils.randomSecretKey();
  return withPqKeys({
    spendingKey,
    ownerPub: ownerAddress(spendingKey),
    viewPrivateKey,
    viewPublicKey: secp256k1.getPublicKey(viewPrivateKey, true),
    spendPrivateKey,
    spendPublicKey: secp256k1.getPublicKey(spendPrivateKey, true),
  });
}

export function publicIdentity(keys: PrivacyKeys): PublicIdentity {
  return {
    ownerPub: keys.ownerPub,
    viewPublicKey: keys.viewPublicKey,
    spendPublicKey: keys.spendPublicKey,
    pqViewPublicKey: keys.pqViewPublicKey,
  };
}
