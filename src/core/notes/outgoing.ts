import { noteAad, openWithSecretKey, parseSealed, sealForPublicKey, serializeSealed } from "../crypto/encryption.js";
import { randomNonZeroField } from "../crypto/field.js";
import type { PrivacyKeys, PublicIdentity } from "../crypto/keys.js";
import { noteCommitment, noteNullifier } from "../crypto/note.js";
import { NOTE_V3_VERSION, openNoteV3, sealNoteV3 } from "../crypto/noteV3.js";
import type { NotePlaintext, ShieldedNote } from "../crypto/primitives.js";
import { deriveStealthAddress, recognizeStealthAddress } from "../crypto/stealth.js";
import { decodeNotePlaintext, encodeNotePlaintext } from "../pool/plaintext.js";

/**
 * Note delivery formats.
 *  - 1: secp256k1 ECDH + additive stealth tweak + AES-256-GCM (docs/note-format-v2.md era). Still readable.
 *  - 3: X-Wing hybrid PQ envelope with a recipient-detection tag (docs/note-format-v3.md).
 * "auto" (the default) uses 3 whenever the recipient publishes a PQ viewing key, which every identity made by
 * generatePrivacyKeys() does. It falls back to 1 only for older identities that have no PQ key; the chosen format
 * is reported on the note so callers can refuse the fallback (format: 3 throws instead).
 */
export type NoteFormat = 1 | 3;
export const DEFAULT_NOTE_FORMAT = "auto" as const;

export interface OutgoingNote {
  commitment: bigint;
  nullifier: bigint | null;
  encryptedValue: Buffer;
  /** Format 1: hex one-time stealth point. Format 3: hex 16-byte detection tag (no curve point is published). */
  stealthAddress: string;
  /** Format 1: secp256k1 ephemeral key. Format 3: empty (the X-Wing ciphertext is inside encryptedValue). */
  ephemeralPublicKey: Uint8Array;
  format: NoteFormat;
  assetId: bigint;
  value: bigint;
  blinding: bigint;
  rho: bigint;
  ownerPub: bigint;
}

export interface SealedNote {
  encryptedValue: Buffer;
  stealthAddress: string;
  ephemeralPublicKey: Uint8Array;
  format: NoteFormat;
}

/** Encrypts an encoded note plaintext to a recipient in the requested (or best available) format. */
export function sealNoteForRecipient(
  recipient: PublicIdentity,
  plaintext: Uint8Array,
  commitment: bigint,
  format: NoteFormat | "auto" = DEFAULT_NOTE_FORMAT,
): SealedNote {
  const pq = recipient.pqViewPublicKey;
  if (format === 3 || (format === "auto" && pq !== undefined)) {
    if (pq === undefined) throw new Error("recipient has no PQ viewing key; it cannot receive note format v3");
    const { sealed, tag } = sealNoteV3(pq, plaintext, noteAad(commitment));
    return {
      encryptedValue: sealed,
      stealthAddress: Buffer.from(tag).toString("hex"),
      ephemeralPublicKey: new Uint8Array(0),
      format: 3,
    };
  }
  const stealth = deriveStealthAddress(recipient.spendPublicKey, recipient.viewPublicKey);
  const encryptedValue = serializeSealed(
    sealForPublicKey(recipient.viewPublicKey, plaintext, noteAad(commitment), undefined, {
      secretKey: stealth.ephemeralSecretKey,
      publicKey: stealth.ephemeralPublicKey,
    }),
  );
  return {
    encryptedValue,
    stealthAddress: Buffer.from(stealth.stealthPublicKey).toString("hex"),
    ephemeralPublicKey: stealth.ephemeralPublicKey,
    format: 1,
  };
}

export function buildOutgoingNote(params: {
  value: bigint;
  assetId: bigint;
  recipient: PublicIdentity;
  memo?: string;
  /** Set when the sender knows the spending key (a note they themselves can spend). */
  spendingKey?: bigint;
  /** Required to derive the nullifier. Unknown until the note is inserted. */
  leafIndex?: bigint;
  rho?: bigint;
  chainHome?: bigint;
  format?: NoteFormat | "auto";
}): OutgoingNote {
  const blinding = randomNonZeroField();
  const rho = params.rho ?? randomNonZeroField();
  const plaintext: NotePlaintext = {
    value: params.value,
    blinding,
    rho,
    assetId: params.assetId,
    memo: params.memo ?? "",
  };
  const chainHome = params.chainHome ?? 0n;
  const commitment = noteCommitment({
    value: params.value,
    blinding,
    rho,
    ownerPub: params.recipient.ownerPub,
    assetId: params.assetId,
    chainHome,
  });
  const sealed = sealNoteForRecipient(params.recipient, encodeNotePlaintext(plaintext), commitment, params.format);
  return {
    commitment,
    nullifier:
      params.spendingKey === undefined || params.leafIndex === undefined
        ? null
        : noteNullifier(params.spendingKey, commitment, params.leafIndex),
    ...sealed,
    assetId: params.assetId,
    value: params.value,
    blinding,
    rho,
    ownerPub: params.recipient.ownerPub,
  };
}

/** Reads a delivered note in format 1 or 3. Throws if it is not addressed to these keys or was tampered with. */
export function readNote(keys: PrivacyKeys, note: Pick<OutgoingNote, "encryptedValue" | "commitment" | "stealthAddress">): NotePlaintext {
  if (note.encryptedValue[0] === NOTE_V3_VERSION) {
    const tag = Buffer.from(note.stealthAddress, "hex");
    // The tag is also inside the authenticated header; a relabelled stealthAddress field is refused.
    if (!tag.equals(Buffer.from(note.encryptedValue.subarray(2, 18)))) {
      throw new Error("detection tag does not match the envelope");
    }
    return decodeNotePlaintext(openNoteV3(keys.pqViewSecretKey, note.encryptedValue, noteAad(note.commitment)));
  }
  const blob = parseSealed(note.encryptedValue);
  const recognized = recognizeStealthAddress(
    keys.viewPrivateKey,
    keys.spendPublicKey,
    blob.ephemeralPublicKey,
    Buffer.from(note.stealthAddress, "hex"),
  );
  if (!recognized) throw new Error("stealth address was not recognized by this view key");
  const plaintext = decodeNotePlaintext(openWithSecretKey(keys.viewPrivateKey, blob, noteAad(note.commitment)));
  return plaintext;
}

export function toShieldedNote(note: OutgoingNote, leafIndex?: number): ShieldedNote {
  return {
    commitment: note.commitment,
    nullifier: note.nullifier,
    encryptedValue: note.encryptedValue,
    stealthAddress: note.stealthAddress,
    assetId: note.assetId,
    leafIndex,
  };
}
