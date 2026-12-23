import { describe, expect, it } from "vitest";
import {
  SCHEME_HYBRID_PQ,
  SCHEME_SECP256K1,
  checkScheme1Announcement,
  checkScheme3Announcement,
  decodeAnnouncementMetadata,
  decodeStealthMetaAddress,
  encodeAnnouncementMetadata,
  encodeStealthMetaAddress,
  filterByViewTag,
  generateScheme1Keys,
  generateScheme1StealthAddress,
  generateScheme3Keys,
  generateScheme3StealthAddress,
  scanAnnouncementsChunked,
  viewTagMatches,
  type AnnouncementRecord,
} from "../src/sdk/stealthAnnounce.js";

function seed128(): Uint8Array {
  const seed = new Uint8Array(128);
  crypto.getRandomValues(seed);
  seed[0] = (seed[0]! % 0x7f) + 1;
  seed[32] = (seed[32]! % 0x7f) + 1;
  if (seed[0] === seed[32] && seed[1] === seed[33]) seed[33] = seed[33]! ^ 0xff;
  return seed;
}

describe("stealth meta-address encoding", () => {
  it("round-trips schemeId 1 and schemeId 3", () => {
    const s1 = generateScheme1Keys();
    const meta1 = encodeStealthMetaAddress({
      schemeId: SCHEME_SECP256K1,
      spendingPubKey: s1.spendingPubKey,
      viewingPubKey: s1.viewingPubKey,
    });
    expect(meta1.length).toBe(66);
    const decoded1 = decodeStealthMetaAddress(meta1);
    expect(decoded1.schemeId).toBe(SCHEME_SECP256K1);
    expect(Buffer.from(decoded1.spendingPubKey).equals(Buffer.from(s1.spendingPubKey))).toBe(true);

    const s3 = generateScheme3Keys(seed128());
    const meta3 = encodeStealthMetaAddress({
      schemeId: SCHEME_HYBRID_PQ,
      spendingPubKey: s3.spendingPubKey,
      viewingPubKey: s3.viewingPubKey,
      kemEncapsulationKey: s3.kemPublicKey,
    });
    expect(meta3.length).toBe(1250);
    const decoded3 = decodeStealthMetaAddress(meta3);
    expect(decoded3.schemeId).toBe(SCHEME_HYBRID_PQ);
    expect(decoded3.kemEncapsulationKey?.length).toBe(1184);
  });

  it("rejects the wrong length", () => {
    expect(() => decodeStealthMetaAddress(new Uint8Array(65))).toThrow(/66 bytes|1250 bytes/);
  });
});

describe("announcement metadata", () => {
  it("encodes a view tag and an optional asset hint", () => {
    const onlyTag = encodeAnnouncementMetadata({ viewTag: 0xab });
    expect(onlyTag).toEqual(Uint8Array.of(0xab));
    expect(decodeAnnouncementMetadata(onlyTag)).toEqual({ viewTag: 0xab });

    const hinted = encodeAnnouncementMetadata({
      viewTag: 0x11,
      asset: "0x00000000000000000000000000000000000000aa",
      amount: 1_000_000n,
    });
    expect(hinted.length).toBe(57);
    const decoded = decodeAnnouncementMetadata(hinted);
    expect(decoded.viewTag).toBe(0x11);
    expect(decoded.amount).toBe(1_000_000n);
    expect(decoded.asset).toBe("0x00000000000000000000000000000000000000aa");
  });
});

describe("schemeId 1 and schemeId 3 announcements", () => {
  it("lets the recipient recognize a schemeId 1 payment and skip others by view tag", () => {
    const recipient = generateScheme1Keys();
    const stranger = generateScheme1Keys();
    const generated = generateScheme1StealthAddress({
      schemeId: SCHEME_SECP256K1,
      spendingPubKey: recipient.spendingPubKey,
      viewingPubKey: recipient.viewingPubKey,
    });
    const announcement: AnnouncementRecord = {
      schemeId: SCHEME_SECP256K1,
      stealthAddress: generated.stealthAddress,
      ephemeralPubKey: generated.ephemeralPubKey,
      metadata: generated.metadata,
    };
    expect(viewTagMatches(announcement, recipient.viewingSecretKey)).toBe(true);
    expect(checkScheme1Announcement(announcement, recipient.viewingSecretKey, recipient.spendingPubKey)).toBe(true);
    expect(checkScheme1Announcement(announcement, stranger.viewingSecretKey, stranger.spendingPubKey)).toBe(false);
  });

  it("lets the recipient recognize a schemeId 3 payment", () => {
    const recipient = generateScheme3Keys(seed128());
    const generated = generateScheme3StealthAddress({
      schemeId: SCHEME_HYBRID_PQ,
      spendingPubKey: recipient.spendingPubKey,
      viewingPubKey: recipient.viewingPubKey,
      kemEncapsulationKey: recipient.kemPublicKey,
    });
    expect(generated.ephemeralPubKey.length).toBe(1121);
    const announcement: AnnouncementRecord = {
      schemeId: SCHEME_HYBRID_PQ,
      stealthAddress: generated.stealthAddress,
      ephemeralPubKey: generated.ephemeralPubKey,
      metadata: generated.metadata,
    };
    expect(
      viewTagMatches(announcement, recipient.viewingSecretKey, {
        kemSecretKey: recipient.kemSecretKey,
        viewingPubKey: recipient.viewingPubKey,
        kemEncapsulationKey: recipient.kemPublicKey,
      }),
    ).toBe(true);
    expect(checkScheme3Announcement(announcement, recipient)).toBe(true);
  });

  it("scans announcements in chunks and keeps only matches", () => {
    const recipient = generateScheme1Keys();
    const stranger = generateScheme1Keys();
    const mine = generateScheme1StealthAddress({
      schemeId: SCHEME_SECP256K1,
      spendingPubKey: recipient.spendingPubKey,
      viewingPubKey: recipient.viewingPubKey,
    });
    const other = generateScheme1StealthAddress({
      schemeId: SCHEME_SECP256K1,
      spendingPubKey: stranger.spendingPubKey,
      viewingPubKey: stranger.viewingPubKey,
    });
    const announcements: AnnouncementRecord[] = [
      {
        schemeId: SCHEME_SECP256K1,
        stealthAddress: other.stealthAddress,
        ephemeralPubKey: other.ephemeralPubKey,
        metadata: other.metadata,
      },
      {
        schemeId: SCHEME_SECP256K1,
        stealthAddress: mine.stealthAddress,
        ephemeralPubKey: mine.ephemeralPubKey,
        metadata: mine.metadata,
      },
    ];
    const tagged = filterByViewTag(announcements, recipient.viewingSecretKey);
    expect(tagged.length).toBeGreaterThanOrEqual(1);
    const found = scanAnnouncementsChunked(
      announcements,
      (a) => checkScheme1Announcement(a, recipient.viewingSecretKey, recipient.spendingPubKey),
      1,
    );
    expect(found).toHaveLength(1);
    expect(found[0]!.stealthAddress).toBe(mine.stealthAddress);
  });
});
