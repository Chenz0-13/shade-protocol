// Makes the SLH-DSA-SHA2-128s fixtures for contracts/evm/test/pq with @noble/post-quantum (independent of the
// Solidity verifier). Test keys only: the seeds are public and must never guard anything real.
// Usage (from the repo root): npm install && cd tools/pq && npm install && node gen_guard_fixtures.mjs
// The ECDSA test key 0xA11CE is the same public constant the forge test uses with vm.sign.
import { slh_dsa_sha2_128s as slh } from "@noble/post-quantum/slh-dsa.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { execSync } from "node:child_process";
// viem resolves from the repo root node_modules. It is the independent EIP-712 implementation the guard is checked against.
import { hashTypedData } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const EVM = new URL("../../contracts/evm/", import.meta.url).pathname;
const FX = EVM + "test/fixtures/pq/";
const hex = (b) => "0x" + Buffer.from(b).toString("hex");
const unhex = (s) => Uint8Array.from(Buffer.from(s.replace(/^0x/, ""), "hex"));
const seed = (label) => {
  const a = sha256(new TextEncoder().encode("shader-pq-test-seed/" + label));
  const b = sha256(a);
  return new Uint8Array([...a, ...b.slice(0, 16)]); // 48 bytes = 3n for n = 16
};
const enc = new TextEncoder();
const ACTION = enc.encode("shader/pq-guard/action/v1");
const PROOF = enc.encode("shader/pq-guard/key-proof/v1");

// 1. Independent differential vectors.
if (!existsSync(FX + "noble_sha2_128s.json")) {
  const out = [];
  const msgs = ["", "shader", "x".repeat(300)];
  for (let i = 0; i < 4; i++) {
    const k = slh.keygen(seed("diff" + i));
    const msg = enc.encode(msgs[i % msgs.length] + (i === 3 ? "" : String(i)));
    const ctx = enc.encode(i % 2 ? "ctx-" + i : "");
    out.push({ pk: hex(k.publicKey), ctx: hex(ctx), msg: hex(msg), sig: hex(slh.sign(msg, k.secretKey, { context: ctx })) });
  }
  writeFileSync(FX + "noble_sha2_128s.json", JSON.stringify(out));
}

// 2. Guard fixtures: two passes, because the rotation action's data contains the pop2 signature.
const k1 = slh.keygen(seed("guard-key-1"));
const k2 = slh.keygen(seed("guard-key-2"));
const path = FX + "guard_sigs.json";
// Always regenerate from scratch: a stale signature would make the test's setUp revert before it prints anything.
let fx = { sigs: {} };
let log = "";
fx.pk1 = hex(k1.publicKey);
fx.pk2 = hex(k2.publicKey);
for (let pass = 0; pass < 3; pass++) {
  writeFileSync(path, JSON.stringify(fx, null, 1));
  log = execSync("forge test --match-test test_PrintSigningMessages -vv", { cwd: EVM, encoding: "utf8" });
  let changed = false;
  for (const m of log.matchAll(/PQMSG (\w+) (0x[0-9a-f]{64})/g)) {
    const [, name, msg] = m;
    if (fx.sigs[name]?.msg === msg) continue;
    const key = name === "act2" || name === "pop2" ? k2 : k1;
    const ctx = name.startsWith("pop") ? PROOF : ACTION;
    fx.sigs[name] = { msg, sig: hex(slh.sign(unhex(msg), key.secretKey, { context: ctx })) };
    changed = true;
  }
  if (!changed) break;
}
// 3. EIP-712 cross-check with viem, plus a wallet-API (signTypedData) ECDSA signature for act0.
const ctx = Object.fromEntries([...log.matchAll(/PQCTX (\w+) (\S+)/g)].map((m) => [m[1], m[2]]));
const data0 = log.match(/PQDATA act0 (0x[0-9a-f]+)/)[1];
const domain = { name: "ShaderPQGuard", version: "2", chainId: Number(ctx.chainId), verifyingContract: ctx.guard };
const actionTyped = {
  domain,
  types: { PQGuardAction: [
    { name: "target", type: "address" }, { name: "data", type: "bytes" },
    { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" },
  ] },
  primaryType: "PQGuardAction",
  message: { target: ctx.timelock, data: data0, nonce: 0n, deadline: 4000000000n },
};
const proofTyped = {
  domain,
  types: { PQGuardKeyProof: [
    { name: "ecdsaKey", type: "address" }, { name: "pqPublicKey", type: "bytes" }, { name: "verifier", type: "address" },
  ] },
  primaryType: "PQGuardKeyProof",
  message: { ecdsaKey: ctx.ecdsa1, pqPublicKey: fx.pk1, verifier: ctx.verifier },
};
const act0Digest = hashTypedData(actionTyped);
const pop1Digest = hashTypedData(proofTyped);
if (act0Digest !== fx.sigs.act0.msg) throw new Error("viem EIP-712 act0 digest differs from the Solidity digest");
if (pop1Digest !== fx.sigs.pop1.msg) throw new Error("viem EIP-712 pop1 digest differs from the Solidity digest");
const testAccount = privateKeyToAccount("0x" + (0xa11cen).toString(16).padStart(64, "0"));
if (testAccount.address.toLowerCase() !== ctx.ecdsa1.toLowerCase()) throw new Error("test key mismatch");
fx.eip712 = {
  ctx: { ...ctx, data0 },
  act0: { digest: act0Digest, ecdsaSig: await testAccount.signTypedData(actionTyped) },
  pop1: { digest: pop1Digest },
};
writeFileSync(path, JSON.stringify(fx, null, 1));
console.log("fixtures written");
