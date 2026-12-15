import { describe, expect, it } from "vitest";
import { formatShieldedAddress, parseShieldedAddress } from "../src/app/address.js";
import { base64UrlToBytes } from "../src/app/bytes.js";
import { openNoteGift, sealNoteGift, type NoteGift } from "../src/app/gift.js";
import { generatePrivacyKeys } from "../src/core/crypto/keys.js";

const keys = generatePrivacyKeys();
const other = generatePrivacyKeys();
const gift: NoteGift = {
  v: 1,
  chainKey: "arbitrum-sepolia",
  commitment: "77",
  value: "5",
  blinding: "8",
  rho: "9",
  assetId: "1",
  chainHome: "421614",
  ownerPub: keys.ownerPub.toString(),
  memo: "",
};

describe("shielded address v2 and gift3", () => {
  it("address v2 carries the PQ viewing key; v1 addresses still parse", () => {
    const v2 = formatShieldedAddress(keys);
    const parsed = parseShieldedAddress(v2);
    expect(parsed.pqViewPublicKey).toEqual(keys.pqViewPublicKey);
    const json = JSON.parse(new TextDecoder().decode(base64UrlToBytes(v2.slice("shader:".length)))) as { v: number };
    expect(json.v).toBe(2);
    const v1 = formatShieldedAddress({
      ownerPub: keys.ownerPub,
      viewPublicKey: keys.viewPublicKey,
      spendPublicKey: keys.spendPublicKey,
    });
    expect(parseShieldedAddress(v1).pqViewPublicKey).toBeUndefined();
    expect(parseShieldedAddress(v1).ownerPub).toBe(keys.ownerPub);
    expect(() => formatShieldedAddress({ ...keys, pqViewPublicKey: keys.pqViewPublicKey.subarray(0, 1215) })).toThrow();
  });

  it("gift3 round-trips with the PQ key and is refused for anyone else", async () => {
    const sealed = await sealNoteGift(parseShieldedAddress(formatShieldedAddress(keys)), gift);
    expect(sealed.startsWith("gift3")).toBe(true);
    expect((await openNoteGift(keys, sealed)).value).toBe("5");
    await expect(openNoteGift(other, sealed)).rejects.toThrow(/view key/);
    await expect(openNoteGift(keys.viewPrivateKey, sealed)).rejects.toThrow(/post-quantum/);
  });

  it("gift3 refuses a changed version, scheme or body byte", async () => {
    const sealed = await sealNoteGift(keys, gift);
    const bytes = base64UrlToBytes(sealed.slice(5));
    for (const at of [0, 1, 600, bytes.length - 1]) {
      const bad = Uint8Array.from(bytes);
      bad[at]! ^= 1;
      const text = "gift3" + Buffer.from(bad).toString("base64url");
      await expect(openNoteGift(keys, text)).rejects.toThrow();
    }
  });

  it("gift1 is still produced for a classical-only recipient and still opens", async () => {
    const sealed = await sealNoteGift({ viewPublicKey: keys.viewPublicKey }, gift);
    expect(sealed.startsWith("gift1")).toBe(true);
    expect((await openNoteGift(keys, sealed)).value).toBe("5");
    expect((await openNoteGift(keys.viewPrivateKey, sealed)).value).toBe("5");
  });
});
