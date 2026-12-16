// SLH-DSA-SHA2-128s fixtures for contracts/evm/test/shadr/WorkBondPq.t.sol, made with @noble/post-quantum
// (independent of the Solidity verifier). Test keys only: the seeds are public and must never protect anything real.
// Usage (from tools/pq): node gen_workbond_fixtures.mjs
import { slh_dsa_sha2_128s as slh } from "@noble/post-quantum/slh-dsa.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { execSync } from "node:child_process";
import { writeFileSync } from "node:fs";
// viem resolves from the repo root node_modules: the independent EIP-712 check.
import { hashTypedData, keccak256, stringToHex } from "viem";

const EVM = new URL("../../contracts/evm/", import.meta.url).pathname;
const path = EVM + "test/fixtures/pq/workbond_sigs.json";
const hex = (b) => "0x" + Buffer.from(b).toString("hex");
const unhex = (s) => Uint8Array.from(Buffer.from(s.replace(/^0x/, ""), "hex"));
const seed = (label) => {
  const a = sha256(new TextEncoder().encode("shader-pq-test-seed/" + label));
  return new Uint8Array([...a, ...sha256(a).slice(0, 16)]);
};
const enc = new TextEncoder();
const KEY_PROOF = enc.encode("shader/workbond/key-proof/v1");
const ATTEST = enc.encode("shader/workbond/attest/v1");
const kA = slh.keygen(seed("workbond-attestor"));
const kR = slh.keygen(seed("workbond-relayer"));
const fx = { pkA: hex(kA.publicKey), pkR: hex(kR.publicKey), sigs: {} };
writeFileSync(path, JSON.stringify(fx, null, 1));
const log = execSync("forge test --match-test test_PrintWorkBondPqMessages -vv", { cwd: EVM, encoding: "utf8" });
for (const [, name, msg] of log.matchAll(/PQMSG (\w+) (0x[0-9a-f]{64})/g)) {
  const key = name === "popR" ? kR : kA;
  const ctx = name.startsWith("pop") ? KEY_PROOF : ATTEST;
  fx.sigs[name] = { msg, sig: hex(slh.sign(unhex(msg), key.secretKey, { context: ctx })) };
}
const ctx = Object.fromEntries([...log.matchAll(/PQCTX (\w+) (\S+)/g)].map((m) => [m[1], m[2]]));
const domain = { name: "ShaderWorkBond", version: "1", chainId: Number(ctx.chainId), verifyingContract: ctx.bond };
const pop = hashTypedData({ domain, primaryType: "OperatorPqKey",
  types: { OperatorPqKey: [{ name: "operator", type: "address" }, { name: "pqPublicKey", type: "bytes" }, { name: "verifier", type: "address" }] },
  message: { operator: ctx.attestor, pqPublicKey: fx.pkA, verifier: ctx.verifier } });
const att = hashTypedData({ domain, primaryType: "Attestation",
  types: { Attestation: [{ name: "attestor", type: "address" }, { name: "subject", type: "uint256" }, { name: "epoch", type: "uint64" }, { name: "verdict", type: "bytes32" }] },
  message: { attestor: ctx.attestor, subject: 5n, epoch: 3n, verdict: keccak256(stringToHex("clean")) } });
if (att !== fx.sigs.attA?.msg) throw new Error("viem EIP-712 attA digest differs from the Solidity digest");
if (pop !== fx.sigs.popA?.msg) throw new Error("viem EIP-712 popA digest differs from the Solidity digest");
if (Object.keys(fx.sigs).length !== 4) throw new Error("expected 4 messages, got " + Object.keys(fx.sigs).length);
writeFileSync(path, JSON.stringify(fx, null, 1));
console.log("workbond fixtures written:", Object.keys(fx.sigs).join(", "));
