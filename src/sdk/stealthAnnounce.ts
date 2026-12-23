import { secp256k1 } from "@noble/curves/secp256k1.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { sha3_256 } from "@noble/hashes/sha3.js";
import { keccak_256 } from "@noble/hashes/sha3.js";
import { ml_kem768 } from "@noble/post-quantum/ml-kem.js";
import { bytesToHex, hexToBytes, utf8 } from "../core/crypto/field.js";

/** ERC-5564 schemeId 1: secp256k1 with view tags. */
export const SCHEME_SECP256K1 = 1;
/** ERC-8441 schemeId 3: hybrid ML-KEM-768 + secp256k1. */
export const SCHEME_HYBRID_PQ = 3;

export const EPH_LEN_SCHEME_1 = 33;
export const EPH_LEN_SCHEME_3 = 1121;
export const MLKEM768_CT_LEN = 1088;
export const MLKEM768_EK_LEN = 1184;
export const META_LEN_SCHEME_1 = 66;
export const META_LEN_SCHEME_3 = 1250;

export const NATIVE_TOKEN_SENTINEL = "0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE";
const NATIVE_SELECTOR = Uint8Array.of(0xee, 0xee, 0xee, 0xee);
const SECP_N = secp256k1.Point.Fn.ORDER;
const HYBRID_DS = utf8("pq-stealth/hybrid-payment/v1");
const OFFSET_DS = utf8("pq-stealth/offset/v1");
const VIEW_TAG_DS = utf8("pq-stealth/view-tag/v1");

export interface StealthMetaAddress {
  schemeId: number;
  spendingPubKey: Uint8Array;
  viewingPubKey: Uint8Array;
  kemEncapsulationKey?: Uint8Array;
}

export interface AnnouncementMetadata {
  viewTag: number;
  asset?: `0x${string}`;
  amount?: bigint;
  selector?: Uint8Array;
}

export interface AnnouncementRecord {
  schemeId: number;
  stealthAddress: `0x${string}`;
  ephemeralPubKey: Uint8Array;
  metadata: Uint8Array;
}

export interface Scheme1Keys {
  spendingSecretKey: Uint8Array;
  viewingSecretKey: Uint8Array;
  spendingPubKey: Uint8Array;
  viewingPubKey: Uint8Array;
}

export interface Scheme3Keys {
  spendingSecretKey: Uint8Array;
  viewingSecretKey: Uint8Array;
  spendingPubKey: Uint8Array;
  viewingPubKey: Uint8Array;
  kemPublicKey: Uint8Array;
  kemSecretKey: Uint8Array;
  kemSeed: Uint8Array;
}

function concat(...parts: Uint8Array[]): Uint8Array {
  const n = parts.reduce((sum, p) => sum + p.length, 0);
  const out = new Uint8Array(n);
  let o = 0;
  for (const p of parts) {
    out.set(p, o);
    o += p.length;
  }
  return out;
}

function compressedPrefixOk(key: Uint8Array, offset = 0): boolean {
  const tag = key[offset];
  return tag === 0x02 || tag === 0x03;
}

function requireCompressed(key: Uint8Array, label: string): void {
  if (key.length !== 33 || !compressedPrefixOk(key)) throw new Error(`${label} must be a 33-byte compressed secp256k1 key`);
  secp256k1.Point.fromBytes(key);
}

function u256be(bytes: Uint8Array): bigint {
  let n = 0n;
  for (const b of bytes) n = (n << 8n) + BigInt(b);
  return n;
}

function addressFromPoint(point: ReturnType<typeof secp256k1.Point.fromBytes>): `0x${string}` {
  const uncompressed = point.toBytes(false);
  const hash = keccak_256(uncompressed.subarray(1));
  return `0x${bytesToHex(hash.subarray(12))}`;
}

function ecdhX(secretKey: Uint8Array, publicKey: Uint8Array): Uint8Array {
  const shared = secp256k1.getSharedSecret(secretKey, publicKey, true);
  return shared.subarray(1);
}

/** Encode a stealth meta-address for schemeId 1 (66 bytes) or schemeId 3 (1250 bytes). */
export function encodeStealthMetaAddress(meta: StealthMetaAddress): Uint8Array {
  requireCompressed(meta.spendingPubKey, "spendingPubKey");
  requireCompressed(meta.viewingPubKey, "viewingPubKey");
  if (meta.schemeId === SCHEME_SECP256K1) {
    if (meta.kemEncapsulationKey && meta.kemEncapsulationKey.length !== 0) {
      throw new Error("schemeId 1 meta-address does not carry an ML-KEM key");
    }
    return concat(meta.spendingPubKey, meta.viewingPubKey);
  }
  if (meta.schemeId === SCHEME_HYBRID_PQ) {
    const ek = meta.kemEncapsulationKey;
    if (!ek || ek.length !== MLKEM768_EK_LEN) throw new Error("schemeId 3 meta-address needs a 1184-byte ML-KEM-768 key");
    return concat(meta.spendingPubKey, meta.viewingPubKey, ek);
  }
  throw new Error(`unsupported schemeId ${meta.schemeId}`);
}

/** Decode a stealth meta-address. Length selects schemeId 1 (66) or schemeId 3 (1250). */
export function decodeStealthMetaAddress(bytes: Uint8Array, schemeId?: number): StealthMetaAddress {
  const inferred = bytes.length === META_LEN_SCHEME_1 ? SCHEME_SECP256K1 : bytes.length === META_LEN_SCHEME_3 ? SCHEME_HYBRID_PQ : 0;
  const scheme = schemeId ?? inferred;
  if (scheme === SCHEME_SECP256K1) {
    if (bytes.length !== META_LEN_SCHEME_1) throw new Error("schemeId 1 meta-address must be 66 bytes");
    const spendingPubKey = bytes.subarray(0, 33);
    const viewingPubKey = bytes.subarray(33, 66);
    requireCompressed(spendingPubKey, "spendingPubKey");
    requireCompressed(viewingPubKey, "viewingPubKey");
    return { schemeId: SCHEME_SECP256K1, spendingPubKey, viewingPubKey };
  }
  if (scheme === SCHEME_HYBRID_PQ) {
    if (bytes.length !== META_LEN_SCHEME_3) throw new Error("schemeId 3 meta-address must be 1250 bytes");
    const spendingPubKey = bytes.subarray(0, 33);
    const viewingPubKey = bytes.subarray(33, 66);
    const kemEncapsulationKey = bytes.subarray(66);
    requireCompressed(spendingPubKey, "spendingPubKey");
    requireCompressed(viewingPubKey, "viewingPubKey");
    if (kemEncapsulationKey.length !== MLKEM768_EK_LEN) throw new Error("schemeId 3 encapsulation key must be 1184 bytes");
    return { schemeId: SCHEME_HYBRID_PQ, spendingPubKey, viewingPubKey, kemEncapsulationKey };
  }
  throw new Error("meta-address length must be 66 bytes (schemeId 1) or 1250 bytes (schemeId 3)");
}

export function encodeStealthMetaAddressHex(meta: StealthMetaAddress): `0x${string}` {
  return `0x${bytesToHex(encodeStealthMetaAddress(meta))}`;
}

export function decodeStealthMetaAddressHex(hex: string, schemeId?: number): StealthMetaAddress {
  const stripped = hex.startsWith("0x") || hex.startsWith("0X") ? hex.slice(2) : hex;
  return decodeStealthMetaAddress(hexToBytes(stripped), schemeId);
}

/**
 * ERC-5564 announcement metadata. Byte 0 is the view tag.
 * Optional hint: 4-byte selector, 20-byte asset, 32-byte amount.
 */
export function encodeAnnouncementMetadata(meta: AnnouncementMetadata): Uint8Array {
  if (!Number.isInteger(meta.viewTag) || meta.viewTag < 0 || meta.viewTag > 255) {
    throw new Error("view tag must be a byte");
  }
  if (meta.asset === undefined && meta.amount === undefined && meta.selector === undefined) {
    return Uint8Array.of(meta.viewTag);
  }
  const selector = meta.selector ?? (meta.asset === undefined || meta.asset.toLowerCase() === NATIVE_TOKEN_SENTINEL.toLowerCase()
    ? NATIVE_SELECTOR
    : hexToBytes("a9059cbb"));
  if (selector.length !== 4) throw new Error("selector must be 4 bytes");
  const assetHex = (meta.asset ?? NATIVE_TOKEN_SENTINEL).slice(2);
  if (assetHex.length !== 40) throw new Error("asset must be a 20-byte address");
  const asset = hexToBytes(assetHex);
  const amount = meta.amount ?? 0n;
  if (amount < 0n || amount >= 1n << 256n) throw new Error("amount must fit in 32 bytes");
  const amountBytes = new Uint8Array(32);
  let n = amount;
  for (let i = 31; i >= 0; i--) {
    amountBytes[i] = Number(n & 0xffn);
    n >>= 8n;
  }
  return concat(Uint8Array.of(meta.viewTag), selector, asset, amountBytes);
}

export function decodeAnnouncementMetadata(metadata: Uint8Array): AnnouncementMetadata {
  if (metadata.length === 0) throw new Error("metadata must include a view tag");
  const viewTag = metadata[0]!;
  if (metadata.length === 1) return { viewTag };
  if (metadata.length < 57) throw new Error("token hint metadata must be 57 bytes when present");
  const selector = metadata.subarray(1, 5);
  const asset = `0x${bytesToHex(metadata.subarray(5, 25))}` as `0x${string}`;
  const amount = u256be(metadata.subarray(25, 57));
  return { viewTag, selector, asset, amount };
}

export function generateScheme1Keys(
  spendingSecretKey: Uint8Array = secp256k1.utils.randomSecretKey(),
  viewingSecretKey: Uint8Array = secp256k1.utils.randomSecretKey(),
): Scheme1Keys {
  return {
    spendingSecretKey,
    viewingSecretKey,
    spendingPubKey: secp256k1.getPublicKey(spendingSecretKey, true),
    viewingPubKey: secp256k1.getPublicKey(viewingSecretKey, true),
  };
}

export function generateScheme3Keys(seed: Uint8Array): Scheme3Keys {
  if (seed.length !== 128) throw new Error("schemeId 3 seed must be 128 bytes");
  const spendingSecretKey = seed.subarray(0, 32);
  const viewingSecretKey = seed.subarray(32, 64);
  const kemSeed = seed.subarray(64, 128);
  const spend = u256be(spendingSecretKey);
  const view = u256be(viewingSecretKey);
  if (spend <= 0n || spend >= SECP_N) throw new Error("spending seed is not a valid scalar");
  if (view <= 0n || view >= SECP_N) throw new Error("viewing seed is not a valid scalar");
  if (bytesEqual(spendingSecretKey, viewingSecretKey)) throw new Error("spending and viewing seeds must differ");
  const kem = ml_kem768.keygen(kemSeed);
  return {
    spendingSecretKey,
    viewingSecretKey,
    spendingPubKey: secp256k1.getPublicKey(spendingSecretKey, true),
    viewingPubKey: secp256k1.getPublicKey(viewingSecretKey, true),
    kemPublicKey: kem.publicKey,
    kemSecretKey: kem.secretKey,
    kemSeed,
  };
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a[i]! ^ b[i]!;
  return d === 0;
}

function scheme1SharedHash(viewingSecretOrEphSecret: Uint8Array, peerPub: Uint8Array): Uint8Array {
  return sha256(secp256k1.getSharedSecret(viewingSecretOrEphSecret, peerPub, true));
}

export function generateScheme1StealthAddress(
  meta: StealthMetaAddress,
  ephemeralSecretKey: Uint8Array = secp256k1.utils.randomSecretKey(),
): { stealthAddress: `0x${string}`; ephemeralPubKey: Uint8Array; viewTag: number; metadata: Uint8Array } {
  if (meta.schemeId !== SCHEME_SECP256K1) throw new Error("expected schemeId 1");
  const ephemeralPubKey = secp256k1.getPublicKey(ephemeralSecretKey, true);
  const hashed = scheme1SharedHash(ephemeralSecretKey, meta.viewingPubKey);
  const viewTag = hashed[0]!;
  const tweak = u256be(hashed) % SECP_N;
  if (tweak === 0n) throw new Error("stealth tweak collapsed to zero");
  const stealth = secp256k1.Point.fromBytes(meta.spendingPubKey).add(secp256k1.Point.BASE.multiply(tweak));
  return {
    stealthAddress: addressFromPoint(stealth),
    ephemeralPubKey,
    viewTag,
    metadata: Uint8Array.of(viewTag),
  };
}

function hybridCombine(
  ssEc: Uint8Array,
  ssPq: Uint8Array,
  epk: Uint8Array,
  ct: Uint8Array,
  viewingPk: Uint8Array,
  ek: Uint8Array,
): Uint8Array {
  return sha3_256(concat(HYBRID_DS, ssEc, ssPq, epk, ct, viewingPk, ek));
}

function scheme3Offset(ss: Uint8Array): bigint {
  const base = sha256(concat(OFFSET_DS, ss));
  const scalar = u256be(base);
  if (scalar === 0n || scalar >= SECP_N) throw new Error("schemeId 3 offset out of range");
  return scalar;
}

function scheme3ViewTag(ss: Uint8Array): number {
  return sha256(concat(VIEW_TAG_DS, ss))[0]!;
}

export function generateScheme3StealthAddress(
  meta: StealthMetaAddress,
  ephemeralSecretKey: Uint8Array = secp256k1.utils.randomSecretKey(),
  encapsMsg?: Uint8Array,
): { stealthAddress: `0x${string}`; ephemeralPubKey: Uint8Array; viewTag: number; metadata: Uint8Array } {
  if (meta.schemeId !== SCHEME_HYBRID_PQ || !meta.kemEncapsulationKey) throw new Error("expected schemeId 3");
  for (let attempt = 0; attempt < 8; attempt++) {
    const esk = attempt === 0 ? ephemeralSecretKey : secp256k1.utils.randomSecretKey();
    const epk = secp256k1.getPublicKey(esk, true);
    const ssEc = ecdhX(esk, meta.viewingPubKey);
    const encapsulated = encapsMsg && attempt === 0
      ? ml_kem768.encapsulate(meta.kemEncapsulationKey, encapsMsg)
      : ml_kem768.encapsulate(meta.kemEncapsulationKey);
    const ss = hybridCombine(ssEc, encapsulated.sharedSecret, epk, encapsulated.cipherText, meta.viewingPubKey, meta.kemEncapsulationKey);
    try {
      const offset = scheme3Offset(ss);
      const stealth = secp256k1.Point.fromBytes(meta.spendingPubKey).add(secp256k1.Point.BASE.multiply(offset));
      const viewTag = scheme3ViewTag(ss);
      return {
        stealthAddress: addressFromPoint(stealth),
        ephemeralPubKey: concat(epk, encapsulated.cipherText),
        viewTag,
        metadata: Uint8Array.of(viewTag),
      };
    } catch {
      continue;
    }
  }
  throw new Error("schemeId 3 offset retry exhausted");
}

/** Fast view-tag check. Scheme 1 needs only ECDH. Scheme 3 still needs ML-KEM decapsulation. */
export function viewTagMatches(
  announcement: AnnouncementRecord,
  viewingSecretKey: Uint8Array,
  scheme3?: { kemSecretKey: Uint8Array; viewingPubKey: Uint8Array; kemEncapsulationKey: Uint8Array },
): boolean {
  if (announcement.metadata.length === 0) return false;
  const tag = announcement.metadata[0]!;
  if (announcement.schemeId === SCHEME_SECP256K1) {
    if (announcement.ephemeralPubKey.length !== EPH_LEN_SCHEME_1) return false;
    try {
      return scheme1SharedHash(viewingSecretKey, announcement.ephemeralPubKey)[0] === tag;
    } catch {
      return false;
    }
  }
  if (announcement.schemeId === SCHEME_HYBRID_PQ) {
    if (!scheme3 || announcement.ephemeralPubKey.length !== EPH_LEN_SCHEME_3) return false;
    try {
      const epk = announcement.ephemeralPubKey.subarray(0, 33);
      const ct = announcement.ephemeralPubKey.subarray(33);
      const ssEc = ecdhX(viewingSecretKey, epk);
      const ssPq = ml_kem768.decapsulate(ct, scheme3.kemSecretKey);
      const ss = hybridCombine(ssEc, ssPq, epk, ct, scheme3.viewingPubKey, scheme3.kemEncapsulationKey);
      return scheme3ViewTag(ss) === tag;
    } catch {
      return false;
    }
  }
  return false;
}

export function checkScheme1Announcement(
  announcement: AnnouncementRecord,
  viewingSecretKey: Uint8Array,
  spendingPubKey: Uint8Array,
): boolean {
  if (!viewTagMatches(announcement, viewingSecretKey)) return false;
  try {
    const hashed = scheme1SharedHash(viewingSecretKey, announcement.ephemeralPubKey);
    const tweak = u256be(hashed) % SECP_N;
    if (tweak === 0n) return false;
    const stealth = secp256k1.Point.fromBytes(spendingPubKey).add(secp256k1.Point.BASE.multiply(tweak));
    return addressFromPoint(stealth) === announcement.stealthAddress.toLowerCase();
  } catch {
    return false;
  }
}

export function checkScheme3Announcement(
  announcement: AnnouncementRecord,
  keys: Pick<Scheme3Keys, "viewingSecretKey" | "spendingPubKey" | "viewingPubKey" | "kemSecretKey" | "kemPublicKey">,
): boolean {
  if (
    !viewTagMatches(announcement, keys.viewingSecretKey, {
      kemSecretKey: keys.kemSecretKey,
      viewingPubKey: keys.viewingPubKey,
      kemEncapsulationKey: keys.kemPublicKey,
    })
  ) {
    return false;
  }
  try {
    const epk = announcement.ephemeralPubKey.subarray(0, 33);
    const ct = announcement.ephemeralPubKey.subarray(33);
    const ssEc = ecdhX(keys.viewingSecretKey, epk);
    const ssPq = ml_kem768.decapsulate(ct, keys.kemSecretKey);
    const ss = hybridCombine(ssEc, ssPq, epk, ct, keys.viewingPubKey, keys.kemPublicKey);
    const offset = scheme3Offset(ss);
    const stealth = secp256k1.Point.fromBytes(keys.spendingPubKey).add(secp256k1.Point.BASE.multiply(offset));
    return addressFromPoint(stealth) === announcement.stealthAddress.toLowerCase();
  } catch {
    return false;
  }
}

/**
 * Scan announcements in chunks. View-tag mismatches skip the address check.
 * `chunkSize` defaults to 64.
 */
export function scanAnnouncementsChunked(
  announcements: readonly AnnouncementRecord[],
  match: (announcement: AnnouncementRecord) => boolean,
  chunkSize = 64,
): AnnouncementRecord[] {
  if (!Number.isInteger(chunkSize) || chunkSize <= 0) throw new Error("chunkSize must be a positive integer");
  const found: AnnouncementRecord[] = [];
  for (let i = 0; i < announcements.length; i += chunkSize) {
    const chunk = announcements.slice(i, i + chunkSize);
    for (const announcement of chunk) {
      if (announcement.metadata.length === 0) continue;
      if (match(announcement)) found.push(announcement);
    }
  }
  return found;
}

export function filterByViewTag(
  announcements: readonly AnnouncementRecord[],
  viewingSecretKey: Uint8Array,
  scheme3?: { kemSecretKey: Uint8Array; viewingPubKey: Uint8Array; kemEncapsulationKey: Uint8Array },
): AnnouncementRecord[] {
  return announcements.filter((a) => viewTagMatches(a, viewingSecretKey, scheme3));
}
