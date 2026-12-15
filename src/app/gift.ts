import { hkdf } from "@noble/hashes/hkdf.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { fieldToBe32, utf8 } from "../core/crypto/field.js";
import { PQ_KEM_CIPHERTEXT_BYTES, PQ_KEM_PUBLIC_KEY_BYTES } from "../core/crypto/pqKeys.js";
import { generateCurveKeyPair, noteEncryptionKey, sharedSecret } from "../core/crypto/stealth.js";
import { bytesToBase64Url, base64UrlToBytes, concatBytes, copyBytes } from "./bytes.js";
import { VaultError } from "./vault.js";

const PREFIX = "gift1";
const GIFT_AAD = utf8("shade.gift.v1");
/** Gift format 3: X-Wing (ML-KEM-768 + X25519), HKDF-SHA256, AES-256-GCM. Same scheme id as note format v3. */
const PREFIX_V3 = "gift3";
const GIFT_V3_VERSION = 3;
const GIFT_V3_SCHEME = 1;
const GIFT_V3_SALT = sha256(utf8("shade.gift.v3.salt"));
const GIFT_V3_HEAD = 2 + PQ_KEM_CIPHERTEXT_BYTES;

/** Who a gift is for. With a PQ viewing key the gift is sealed as gift3; without one it falls back to gift1. */
export interface GiftRecipient {
  viewPublicKey: Uint8Array;
  pqViewPublicKey?: Uint8Array;
}

/** Keys that can open a gift. gift3 needs pqViewSecretKey; gift1 needs viewPrivateKey. */
export interface GiftKeys {
  viewPrivateKey: Uint8Array;
  pqViewSecretKey?: Uint8Array;
}

export interface NoteGift {
  v: 1;
  chainKey: string;
  commitment: string;
  value: string;
  blinding: string;
  rho: string;
  assetId: string;
  chainHome: string;
  ownerPub: string;
  memo: string;
}

/** Associated data for a gift. Matches the byte layout the SDK can open. */
export function giftAad(): Uint8Array {
  return GIFT_AAD;
}

/**
 * Associated data the on-chain note format uses. Exposed so tests can
 * compare it with `noteAad` from the SDK.
 */
export function protocolNoteAad(commitment: bigint): Uint8Array {
  return concatBytes([utf8("shade.note.v1|"), fieldToBe32(commitment)]);
}

export async function sealForViewKey(
  viewPublicKey: Uint8Array,
  plaintext: Uint8Array,
  aad: Uint8Array,
): Promise<Uint8Array> {
  const ephemeral = generateCurveKeyPair();
  const keyBytes = noteEncryptionKey(sharedSecret(ephemeral.secretKey, viewPublicKey));
  const iv = new Uint8Array(12);
  crypto.getRandomValues(iv);
  const cryptoKey = await crypto.subtle.importKey("raw", copyBytes(keyBytes), "AES-GCM", false, ["encrypt"]);
  const sealed = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: "AES-GCM", iv: copyBytes(iv), additionalData: copyBytes(aad) },
      cryptoKey,
      copyBytes(plaintext),
    ),
  );
  if (sealed.length < 16) throw new VaultError("Could not seal this note.");
  const ciphertext = sealed.subarray(0, sealed.length - 16);
  const tag = sealed.subarray(sealed.length - 16);
  return concatBytes([Uint8Array.of(1), ephemeral.publicKey, iv, tag, ciphertext]);
}

export async function openForViewKey(
  viewPrivateKey: Uint8Array,
  blob: Uint8Array,
  aad: Uint8Array,
): Promise<Uint8Array> {
  if (blob.length < 1 + 33 + 12 + 16 || blob[0] !== 1) throw new VaultError("Could not open this note.");
  const ephemeralPublicKey = blob.subarray(1, 34);
  const iv = blob.subarray(34, 46);
  const tag = blob.subarray(46, 62);
  const ciphertext = blob.subarray(62);
  const keyBytes = noteEncryptionKey(sharedSecret(viewPrivateKey, ephemeralPublicKey));
  const cryptoKey = await crypto.subtle.importKey("raw", copyBytes(keyBytes), "AES-GCM", false, ["decrypt"]);
  try {
    return new Uint8Array(
      await crypto.subtle.decrypt(
        { name: "AES-GCM", iv: copyBytes(iv), additionalData: copyBytes(aad) },
        cryptoKey,
        copyBytes(concatBytes([ciphertext, tag])),
      ),
    );
  } catch {
    throw new VaultError("Could not open this note with the unlocked view key.");
  }
}

function giftV3Key(sharedSecret: Uint8Array, kemCiphertext: Uint8Array): Uint8Array {
  return hkdf(sha256, sharedSecret, GIFT_V3_SALT, concatBytes([utf8("shade.gift.v3.key|"), kemCiphertext]), 32);
}

function giftV3Aad(header: Uint8Array): Uint8Array {
  return concatBytes([utf8("shade.gift.v3|"), header]);
}

/** 0x03 || 0x01 || X-Wing ciphertext (1,120) || iv (12) || tag (16) || ciphertext. Header bytes are in the AAD. */
export async function sealForPqViewKey(pqViewPublicKey: Uint8Array, plaintext: Uint8Array): Promise<Uint8Array> {
  if (pqViewPublicKey.length !== PQ_KEM_PUBLIC_KEY_BYTES) throw new VaultError("Could not seal this note.");
  const { cipherText, sharedSecret } = ml_kem768_x25519.encapsulate(pqViewPublicKey);
  const header = Uint8Array.of(GIFT_V3_VERSION, GIFT_V3_SCHEME);
  const iv = new Uint8Array(12);
  crypto.getRandomValues(iv);
  const keyBytes = giftV3Key(sharedSecret, cipherText);
  const cryptoKey = await crypto.subtle.importKey("raw", copyBytes(keyBytes), "AES-GCM", false, ["encrypt"]);
  const sealed = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: "AES-GCM", iv: copyBytes(iv), additionalData: copyBytes(giftV3Aad(header)) },
      cryptoKey,
      copyBytes(plaintext),
    ),
  );
  if (sealed.length < 16) throw new VaultError("Could not seal this note.");
  const ciphertext = sealed.subarray(0, sealed.length - 16);
  const tag = sealed.subarray(sealed.length - 16);
  return concatBytes([header, cipherText, iv, tag, ciphertext]);
}

export async function openForPqViewKey(pqViewSecretKey: Uint8Array, blob: Uint8Array): Promise<Uint8Array> {
  if (blob.length < GIFT_V3_HEAD + 12 + 16 || blob[0] !== GIFT_V3_VERSION || blob[1] !== GIFT_V3_SCHEME) {
    throw new VaultError("Could not open this note.");
  }
  const header = blob.subarray(0, 2);
  const kemCiphertext = blob.subarray(2, GIFT_V3_HEAD);
  const iv = blob.subarray(GIFT_V3_HEAD, GIFT_V3_HEAD + 12);
  const tag = blob.subarray(GIFT_V3_HEAD + 12, GIFT_V3_HEAD + 28);
  const ciphertext = blob.subarray(GIFT_V3_HEAD + 28);
  try {
    const keyBytes = giftV3Key(ml_kem768_x25519.decapsulate(kemCiphertext, pqViewSecretKey), kemCiphertext);
    const cryptoKey = await crypto.subtle.importKey("raw", copyBytes(keyBytes), "AES-GCM", false, ["decrypt"]);
    return new Uint8Array(
      await crypto.subtle.decrypt(
        { name: "AES-GCM", iv: copyBytes(iv), additionalData: copyBytes(giftV3Aad(header)) },
        cryptoKey,
        copyBytes(concatBytes([ciphertext, tag])),
      ),
    );
  } catch {
    throw new VaultError("Could not open this note with the unlocked view key.");
  }
}

/**
 * Seal a gift. A Uint8Array is a classical view public key (gift1, kept for older callers). A recipient with a PQ
 * viewing key gets gift3; a recipient without one gets gift1.
 */
export async function sealNoteGift(to: Uint8Array | GiftRecipient, gift: NoteGift): Promise<string> {
  const plaintext = new TextEncoder().encode(JSON.stringify(gift));
  const recipient: GiftRecipient = to instanceof Uint8Array ? { viewPublicKey: to } : to;
  if (recipient.pqViewPublicKey) {
    return PREFIX_V3 + bytesToBase64Url(await sealForPqViewKey(recipient.pqViewPublicKey, plaintext));
  }
  return PREFIX + bytesToBase64Url(await sealForViewKey(recipient.viewPublicKey, plaintext, giftAad()));
}

/** Open a gift1 or gift3. A Uint8Array is a classical view private key and opens gift1 only. */
export async function openNoteGift(keys: Uint8Array | GiftKeys, gift: string): Promise<NoteGift> {
  const giftKeys: GiftKeys = keys instanceof Uint8Array ? { viewPrivateKey: keys } : keys;
  const trimmed = gift.trim();
  const isV3 = trimmed.startsWith(PREFIX_V3);
  if (!isV3 && !trimmed.startsWith(PREFIX)) {
    throw new VaultError("Paste a private note gift. It starts with gift1 or gift3.");
  }
  let bytes: Uint8Array;
  try {
    bytes = base64UrlToBytes(trimmed.slice(PREFIX.length));
  } catch {
    throw new VaultError("That private note gift could not be read.");
  }
  let plain: Uint8Array;
  if (isV3) {
    if (!giftKeys.pqViewSecretKey) throw new VaultError("This gift needs the post-quantum view key. Unlock notes first.");
    plain = await openForPqViewKey(giftKeys.pqViewSecretKey, bytes);
  } else {
    plain = await openForViewKey(giftKeys.viewPrivateKey, bytes, giftAad());
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(plain));
  } catch {
    throw new VaultError("That private note gift could not be read.");
  }
  if (typeof parsed !== "object" || parsed === null) throw new VaultError("That private note gift could not be read.");
  const record = parsed as Record<string, unknown>;
  if (record.v !== 1) throw new VaultError("That private note gift could not be read.");
  const fields = ["chainKey", "commitment", "value", "blinding", "rho", "assetId", "chainHome", "ownerPub", "memo"] as const;
  const note = { v: 1 as const } as NoteGift;
  for (const field of fields) {
    if (typeof record[field] !== "string" || (record[field] as string).length === 0 && field !== "memo") {
      throw new VaultError("That private note gift could not be read.");
    }
    note[field] = record[field] as string;
  }
  if (typeof record.memo !== "string") throw new VaultError("That private note gift could not be read.");
  note.memo = record.memo;
  return note;
}
