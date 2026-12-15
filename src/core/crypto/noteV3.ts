import { createCipheriv, createDecipheriv, randomBytes, timingSafeEqual } from "node:crypto";
import { hkdf } from "@noble/hashes/hkdf.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { ml_kem768_x25519 } from "@noble/post-quantum/hybrid.js";
import { DecryptionError } from "../errors.js";
import { utf8 } from "./field.js";
import { PQ_KEM_CIPHERTEXT_BYTES, PQ_KEM_PUBLIC_KEY_BYTES } from "./pqEncryption.js";

/**
 * Note envelope v3: post-quantum hybrid note delivery.
 *
 *   version (1) = 0x03
 *   scheme  (1) = 0x01  X-Wing (ML-KEM-768 + X25519, draft-connolly-cfrg-xwing-kem) -> HKDF-SHA-256 -> AES-256-GCM
 *   tag    (16)         recipient-detection tag, HKDF(ss, "tag" | kemCt)
 *   kemCt (1120)        X-Wing ciphertext
 *   iv     (12)
 *   authTag(16)
 *   ciphertext (n)      same JSON plaintext as v1
 *
 * The AEAD key is HKDF(ss, "key" | kemCt) and the associated data is header (version, scheme, tag) || noteAad(commitment),
 * so the header cannot be swapped and the note cannot be moved to another commitment.
 *
 * The detection tag replaces the v1 additive secp256k1 stealth tweak. Only the holder of the X-Wing secret can
 * recompute it, it is unlinkable without that secret, and a quantum attacker who breaks X25519 still has to break
 * ML-KEM-768 to link or read a note. Overhead versus v1 (0x01 || 33-byte point || iv || tag = 62 bytes): 1,166 - 62 = +1,104 bytes.
 * UNAUDITED. Testnet only.
 */
export const NOTE_V3_VERSION = 3;
export const NOTE_SCHEME_XWING_HKDF_AES256GCM = 1;
export const NOTE_V3_TAG_BYTES = 16;
export const NOTE_V3_HEADER_BYTES = 2 + NOTE_V3_TAG_BYTES;
export const NOTE_V3_OVERHEAD_BYTES = NOTE_V3_HEADER_BYTES + PQ_KEM_CIPHERTEXT_BYTES + 12 + 16;

const SALT = sha256(utf8("shade.note.v3.salt"));

export interface NoteV3Header {
  version: number;
  scheme: number;
  tag: Uint8Array;
}

function derive(shared: Uint8Array, kemCt: Uint8Array, label: string, length: number): Uint8Array {
  return hkdf(sha256, shared, SALT, Buffer.concat([utf8(`shade.note.v3.${label}|`), Buffer.from(kemCt)]), length);
}

function header(tag: Uint8Array): Buffer {
  return Buffer.concat([Buffer.from([NOTE_V3_VERSION, NOTE_SCHEME_XWING_HKDF_AES256GCM]), Buffer.from(tag)]);
}

/** Parses the fixed header. Throws DecryptionError if the version or scheme is not one this code supports. */
export function parseNoteV3Header(sealed: Uint8Array): NoteV3Header {
  if (sealed.length < NOTE_V3_OVERHEAD_BYTES) throw new DecryptionError();
  if (sealed[0] !== NOTE_V3_VERSION || sealed[1] !== NOTE_SCHEME_XWING_HKDF_AES256GCM) throw new DecryptionError();
  return { version: sealed[0], scheme: sealed[1], tag: sealed.subarray(2, NOTE_V3_HEADER_BYTES) };
}

/**
 * Seals a note plaintext to a recipient's X-Wing public key. aad must be noteAad(commitment).
 * eseed (64 bytes) is only for deterministic tests; production calls leave it unset.
 */
export function sealNoteV3(
  recipientPqPublicKey: Uint8Array,
  plaintext: Uint8Array,
  aad: Uint8Array,
  eseed?: Uint8Array,
): { sealed: Buffer; tag: Uint8Array } {
  if (recipientPqPublicKey.length !== PQ_KEM_PUBLIC_KEY_BYTES) throw new Error("bad PQ public key length");
  const { cipherText, sharedSecret } =
    eseed === undefined
      ? ml_kem768_x25519.encapsulate(recipientPqPublicKey)
      : ml_kem768_x25519.encapsulate(recipientPqPublicKey, eseed);
  const tag = derive(sharedSecret, cipherText, "tag", NOTE_V3_TAG_BYTES);
  const key = derive(sharedSecret, cipherText, "key", 32);
  const head = header(tag);
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", Buffer.from(key), iv);
  cipher.setAAD(Buffer.concat([head, Buffer.from(aad)]));
  const body = Buffer.concat([cipher.update(Buffer.from(plaintext)), cipher.final()]);
  return { sealed: Buffer.concat([head, Buffer.from(cipherText), iv, cipher.getAuthTag(), body]), tag };
}

/**
 * Recipient detection: one X-Wing decapsulation and a 16-byte constant-time compare. Returns the AEAD key when the
 * note is addressed to this key, null otherwise. Does not touch the ciphertext body.
 */
export function detectNoteV3(pqSecretKey: Uint8Array, sealed: Uint8Array): Uint8Array | null {
  const { tag } = parseNoteV3Header(sealed);
  const kemCt = sealed.subarray(NOTE_V3_HEADER_BYTES, NOTE_V3_HEADER_BYTES + PQ_KEM_CIPHERTEXT_BYTES);
  let shared: Uint8Array;
  try {
    shared = ml_kem768_x25519.decapsulate(kemCt, pqSecretKey);
  } catch {
    return null;
  }
  const expected = derive(shared, kemCt, "tag", NOTE_V3_TAG_BYTES);
  if (!timingSafeEqual(Buffer.from(expected), Buffer.from(tag))) return null;
  return derive(shared, kemCt, "key", 32);
}

/** Opens a v3 envelope. Throws NotAddressedError if the tag does not match, DecryptionError on any tampering. */
export function openNoteV3(pqSecretKey: Uint8Array, sealed: Uint8Array, aad: Uint8Array): Uint8Array {
  const key = detectNoteV3(pqSecretKey, sealed);
  if (key === null) throw new NotAddressedError();
  const off = NOTE_V3_HEADER_BYTES + PQ_KEM_CIPHERTEXT_BYTES;
  const iv = sealed.subarray(off, off + 12);
  const authTag = sealed.subarray(off + 12, off + 28);
  const body = sealed.subarray(off + 28);
  try {
    const decipher = createDecipheriv("aes-256-gcm", Buffer.from(key), Buffer.from(iv));
    decipher.setAAD(Buffer.concat([Buffer.from(sealed.subarray(0, NOTE_V3_HEADER_BYTES)), Buffer.from(aad)]));
    decipher.setAuthTag(Buffer.from(authTag));
    return Buffer.concat([decipher.update(Buffer.from(body)), decipher.final()]);
  } catch {
    throw new DecryptionError();
  }
}

/** The note is a valid v3 envelope but not for this key (the normal case while scanning). */
export class NotAddressedError extends Error {
  constructor() {
    super("note is not addressed to this PQ viewing key");
    this.name = "NotAddressedError";
  }
}
