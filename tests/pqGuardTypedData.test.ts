import { readFileSync } from "node:fs";
import { recoverTypedDataAddress, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { describe, expect, it } from "vitest";
import { guardActionTypedData, guardDigest, guardKeyProofTypedData } from "../src/core/pq/guardTypedData.js";

interface Fixture {
  pk1: Hex;
  eip712: {
    ctx: { chainId: string; guard: Address; timelock: Address; verifier: Address; ecdsa1: Address; data0: Hex };
    act0: { digest: Hex; ecdsaSig: Hex };
    pop1: { digest: Hex };
  };
}

// Written by tools/pq/gen_guard_fixtures.mjs; the same values are asserted against the Solidity guard in forge.
const fx = JSON.parse(readFileSync("contracts/evm/test/fixtures/pq/guard_sigs.json", "utf8")) as Fixture;
const ctx = fx.eip712.ctx;
const act0 = guardActionTypedData({
  chainId: Number(ctx.chainId),
  guard: ctx.guard,
  timelock: ctx.timelock,
  data: ctx.data0,
  nonce: 0n,
  deadline: 4_000_000_000n,
});

describe("ShaderPQGuard EIP-712 client helper", () => {
  it("matches the digests the Solidity guard computes", () => {
    expect(guardDigest(act0)).toBe(fx.eip712.act0.digest);
    const pop1 = guardKeyProofTypedData({
      chainId: Number(ctx.chainId),
      guard: ctx.guard,
      ecdsaKey: ctx.ecdsa1,
      pqPublicKey: fx.pk1,
      verifier: ctx.verifier,
    });
    expect(guardDigest(pop1)).toBe(fx.eip712.pop1.digest);
  });

  it("a wallet signTypedData signature recovers to the guard's ECDSA key", async () => {
    // Public test key used by the forge test (vm.sign). Not a real key.
    const account = privateKeyToAccount(("0x" + (0xa11cen).toString(16).padStart(64, "0")) as Hex);
    const sig = await account.signTypedData(act0);
    expect(sig).toBe(fx.eip712.act0.ecdsaSig);
    expect(await recoverTypedDataAddress({ ...act0, signature: sig })).toBe(ctx.ecdsa1);
  });

  it("binds chain, guard, data and nonce", () => {
    const d = guardDigest(act0);
    expect(guardDigest({ ...act0, domain: { ...act0.domain, chainId: 46630 } })).not.toBe(d);
    expect(guardDigest({ ...act0, domain: { ...act0.domain, verifyingContract: ctx.timelock } })).not.toBe(d);
    expect(guardDigest({ ...act0, message: { ...act0.message, nonce: 1n } })).not.toBe(d);
    expect(guardDigest({ ...act0, message: { ...act0.message, data: (ctx.data0 + "00") as Hex } })).not.toBe(d);
  });
});
