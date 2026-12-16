import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { noteAad } from "../src/core/crypto/encryption.js";
import { generatePrivacyKeys, publicIdentity } from "../src/core/crypto/keys.js";
import {
  NOTE_SCHEME_XWING_HKDF_AES256GCM,
  NOTE_V3_HEADER_BYTES,
  NOTE_V3_OVERHEAD_BYTES,
  NOTE_V3_VERSION,
  NotAddressedError,
  detectNoteV3,
  openNoteV3,
  parseNoteV3Header,
  sealNoteV3,
} from "../src/core/crypto/noteV3.js";
import { pqViewingKeyFromSeed } from "../src/core/crypto/pqEncryption.js";
import { DecryptionError } from "../src/core/errors.js";
import { buildOutgoingNote, readNote } from "../src/core/notes/outgoing.js";
import { encodeNotePlaintext } from "../src/core/pool/plaintext.js";
import { scanNotes } from "../src/sdk/scan.js";

const alice = generatePrivacyKeys();
const bob = generatePrivacyKeys();
const send = (to: typeof alice, value: bigint, format?: 1 | 3) =>
  buildOutgoingNote({ value, assetId: 1n, recipient: publicIdentity(to), memo: "m", chainHome: 46630n, format });

describe("note format v3 (X-Wing envelope with detection tag)", () => {
  it("is the default for new identities and has explicit version and scheme fields", () => {
    const note = send(alice, 10n);
    expect(note.format).toBe(3);
    const h = parseNoteV3Header(note.encryptedValue);
    expect(h.version).toBe(NOTE_V3_VERSION);
    expect(h.scheme).toBe(NOTE_SCHEME_XWING_HKDF_AES256GCM);
    expect(Buffer.from(h.tag).toString("hex")).toBe(note.stealthAddress);
    expect(note.ephemeralPublicKey.length).toBe(0);
    const pt = encodeNotePlaintext({ value: 10n, blinding: note.blinding, rho: note.rho, assetId: 1n, memo: "m" });
    expect(note.encryptedValue.length).toBe(NOTE_V3_OVERHEAD_BYTES + pt.length);
    expect(NOTE_V3_OVERHEAD_BYTES).toBe(1166);
  });

  it("round-trips for the recipient and is refused for anyone else", () => {
    const note = send(alice, 42n);
    expect(readNote(alice, note).value).toBe(42n);
    expect(() => readNote(bob, note)).toThrow(NotAddressedError);
    expect(detectNoteV3(bob.pqViewSecretKey, note.encryptedValue)).toBeNull();
    expect(detectNoteV3(alice.pqViewSecretKey, note.encryptedValue)).not.toBeNull();
  });

  it("tags are unlinkable: two notes to the same recipient carry different tags", () => {
    expect(send(alice, 1n).stealthAddress).not.toBe(send(alice, 1n).stealthAddress);
  });

  it("refuses tampering in every region, another commitment, and a relabelled tag", () => {
    const note = send(alice, 7n);
    const n = note.encryptedValue.length;
    const regions = { version: 0, scheme: 1, tag: 5, kem: 600, kemEnd: 1137, iv: 1140, authTag: 1155, body: n - 1 };
    for (const [name, at] of Object.entries(regions)) {
      const bad = Buffer.from(note.encryptedValue);
      bad[at] ^= 0x01;
      expect(() => openNoteV3(alice.pqViewSecretKey, bad, noteAad(note.commitment)), name).toThrow();
    }
    expect(() => openNoteV3(alice.pqViewSecretKey, note.encryptedValue, noteAad(note.commitment + 1n))).toThrow(
      DecryptionError,
    );
    expect(() => readNote(alice, { ...note, stealthAddress: "00".repeat(16) })).toThrow(/detection tag/);
    expect(() => openNoteV3(alice.pqViewSecretKey, note.encryptedValue.subarray(0, 500), noteAad(1n))).toThrow(
      DecryptionError,
    );
  });

  it("rejects unknown versions and schemes instead of guessing", () => {
    const note = send(alice, 7n);
    for (const [at, value] of [
      [0, 4],
      [1, 2],
      [1, 0],
    ] as const) {
      const bad = Buffer.from(note.encryptedValue);
      bad[at] = value;
      expect(() => parseNoteV3Header(bad)).toThrow(DecryptionError);
    }
  });

  it("format 1 notes are still readable, and the fallback only happens for identities without a PQ key", () => {
    const v1 = send(alice, 5n, 1);
    expect(v1.format).toBe(1);
    expect(v1.encryptedValue[0]).toBe(1);
    expect(readNote(alice, v1).value).toBe(5n);
    const { pqViewPublicKey: _pq, ...legacy } = publicIdentity(alice);
    expect(_pq).toBeDefined();
    expect(buildOutgoingNote({ value: 1n, assetId: 1n, recipient: legacy }).format).toBe(1);
    expect(() => buildOutgoingNote({ value: 1n, assetId: 1n, recipient: legacy, format: 3 })).toThrow(/PQ viewing key/);
  });

  it("scanning a mixed v1/v3 stream finds exactly the recipient's notes", () => {
    const stream = [send(alice, 1n), send(bob, 2n), send(alice, 3n, 1), send(bob, 4n, 1), send(alice, 5n)];
    expect(scanNotes(alice, stream).map((n) => n.plaintext.value)).toEqual([1n, 3n, 5n]);
    expect(scanNotes(bob, stream).map((n) => n.plaintext.value)).toEqual([2n, 4n]);
  });

  it("known-answer: X-Wing draft-11 vector 0 encapsulation gives a fixed detection tag", () => {
    const v = (JSON.parse(readFileSync("tests/fixtures/pq/xwing_draft11.json", "utf8")) as { seed: string; eseed: string }[])[0]!;
    const keys = pqViewingKeyFromSeed(Uint8Array.from(Buffer.from(v.seed, "hex")));
    const aad = noteAad(99n);
    const { sealed, tag } = sealNoteV3(keys.publicKey, new Uint8Array([1, 2, 3]), aad, Uint8Array.from(Buffer.from(v.eseed, "hex")));
    expect(Buffer.from(tag).toString("hex")).toBe(TAG_KAT);
    expect(Buffer.from(sealed.subarray(0, NOTE_V3_HEADER_BYTES)).toString("hex")).toBe("0301" + TAG_KAT);
    expect(Buffer.from(openNoteV3(keys.secretKey, sealed, aad))).toEqual(Buffer.from([1, 2, 3]));
  });
});

// Cross-checked outside noble: HKDF-SHA256 in Python's hmac/hashlib over the draft's own ss and ct
// (salt sha256("shade.note.v3.salt"), info "shade.note.v3.tag|" || ct, 16 bytes).
const TAG_KAT = "987595915dedf97daacf1ba37f686c8b";
