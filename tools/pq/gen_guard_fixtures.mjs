// Makes the SLH-DSA-SHA2-128s fixtures for contracts/evm/test/pq with @noble/post-quantum (independent of the
// Solidity verifier). Test keys only: the seeds are public and must never guard anything real.
// Usage (from the repo root): cd tools/pq && npm install && node gen_guard_fixtures.mjs
import { slh_dsa_sha2_128s as slh } from "@noble/post-quantum/slh-dsa.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { execSync } from "node:child_process";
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
let fx = existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : { sigs: {} };
fx.pk1 = hex(k1.publicKey);
fx.pk2 = hex(k2.publicKey);
for (let pass = 0; pass < 3; pass++) {
  writeFileSync(path, JSON.stringify(fx, null, 1));
  const log = execSync("forge test --match-test test_PrintSigningMessages -vv", { cwd: EVM, encoding: "utf8" });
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
writeFileSync(path, JSON.stringify(fx, null, 1));
console.log("fixtures written");
