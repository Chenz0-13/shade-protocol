// TESTNET ONLY (Robinhood Chain testnet, 46630). Deploys the EIP-712 ShaderPQGuard in front of the live
// ShadrTimelock and queues the 14-day setProposer(guard) hand-off from the current proposer.
//
// Secrets: the deployer key (evm.json) and the SLH-DSA seed (pq-guard-testnet.json) are read from
// /workspace/shader-testnet-wallets/ and used in memory only. Nothing secret is printed or written.
// Usage (from tools/pq): node deploy-guard-eip712.mjs        (RPC_URL=http://127.0.0.1:8545 for an anvil fork dry run)
import { slh_dsa_sha2_128s as slh } from "@noble/post-quantum/slh-dsa.js";
import { readFileSync, writeFileSync } from "node:fs";
import {
  createPublicClient, createWalletClient, defineChain, encodeFunctionData, getContractAddress, hashTypedData, http,
  keccak256, toHex, hexToBytes, stringToHex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

const CHAIN_ID = 46630;
const RPC = process.env.RPC_URL ?? "https://rpc.testnet.chain.robinhood.com";
const OUTFILE = process.env.OUT_FILE ?? "/workspace/shader-pq/testnet-deploy-eip712.json";
const DEPLOYER = "0xF476e0D4936163102C3eaDBd44082DB943dC9F6f";
const LIVE_TIMELOCK = "0x66b1B1A92b474AA5c02cea4728ADD1675c439a01";
const VERIFIER = "0x8aAa7f7600daA38fD586fE9e3eed6b7bE0612b53"; // SlhDsaVerifier from the first guard deploy
const SALT = keccak256(stringToHex("shader-pq-guard-handoff-1"));
const WALLETS = "/workspace/shader-testnet-wallets/";
const OUT = new URL("../../contracts/evm/out/", import.meta.url).pathname;
const art = (f, c) => JSON.parse(readFileSync(OUT + f + ".sol/" + c + ".json", "utf8"));

const chain = defineChain({ id: CHAIN_ID, name: "robinhood-testnet", nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [RPC] } } });
const pub = createPublicClient({ chain, transport: http(RPC) });
if ((await pub.getChainId()) !== CHAIN_ID) throw new Error("wrong chain");

const w = JSON.parse(readFileSync(WALLETS + "evm.json", "utf8"));
const account = privateKeyToAccount(w.privateKey || w.private_key || w.key);
if (account.address !== DEPLOYER) throw new Error("unexpected deployer");
const wallet = createWalletClient({ chain, account, transport: http(RPC) });
// Pay the network gas price with no tip (this chain charges ~0.01 gwei); never let a client default inflate it.
const gasPrice = await pub.getGasPrice();
const fees = { maxFeePerGas: gasPrice * 2n, maxPriorityFeePerGas: 0n };

const pq = JSON.parse(readFileSync(WALLETS + "pq-guard-testnet.json", "utf8"));
const keys = slh.keygen(hexToBytes("0x" + pq.seedHex));
const pqPub = toHex(keys.publicKey);
const enc = new TextEncoder();
const signPq = (digest, ctx) => toHex(slh.sign(hexToBytes(digest), keys.secretKey, { context: enc.encode(ctx) }));

const TL = art("ShadrTimelock", "ShadrTimelock").abi;
const G = art("ShaderPQGuard", "ShaderPQGuard");
const S = art("ShaderPQStatus", "ShaderPQStatus");
const proposer = await pub.readContract({ address: LIVE_TIMELOCK, abi: TL, functionName: "proposer" });
if (proposer !== DEPLOYER) throw new Error("live timelock proposer is not the deployer: " + proposer);

const out = { chainId: CHAIN_ID, rpc: RPC, deployer: DEPLOYER, timelock: LIVE_TIMELOCK, verifier: VERIFIER, pqPublicKey: pqPub, txs: {}, gas: {} };
const done = async (name, hash) => {
  const r = await pub.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(name + " reverted: " + hash);
  out.txs[name] = hash; out.gas[name] = r.gasUsed.toString();
  console.log(name, hash, "gas", r.gasUsed.toString());
  return r;
};

// 1. Guard. The key proof is EIP-712 over the guard's own (predicted) address.
const nonce = await pub.getTransactionCount({ address: DEPLOYER });
const guardAddr = getContractAddress({ from: DEPLOYER, nonce: BigInt(nonce) });
const domain = { name: "ShaderPQGuard", version: "2", chainId: CHAIN_ID, verifyingContract: guardAddr };
const proofDigest = hashTypedData({ domain, primaryType: "PQGuardKeyProof",
  types: { PQGuardKeyProof: [{ name: "ecdsaKey", type: "address" }, { name: "pqPublicKey", type: "bytes" }, { name: "verifier", type: "address" }] },
  message: { ecdsaKey: DEPLOYER, pqPublicKey: pqPub, verifier: VERIFIER } });
const gHash = await wallet.deployContract({ abi: G.abi, bytecode: G.bytecode.object, ...fees,
  args: [LIVE_TIMELOCK, DEPLOYER, VERIFIER, pqPub, signPq(proofDigest, "shader/pq-guard/key-proof/v1")] });
const gr = await done("ShaderPQGuard", gHash);
if (gr.contractAddress.toLowerCase() !== guardAddr.toLowerCase()) throw new Error("guard address mismatch");
out.ShaderPQGuard = guardAddr;
const onchainProof = await pub.readContract({ address: guardAddr, abi: G.abi, functionName: "keyProofDigest", args: [DEPLOYER, pqPub, VERIFIER] });
if (onchainProof !== proofDigest) throw new Error("key proof digest differs from viem");

// 2. Status contract for the live timelock + new guard.
const vcode = await pub.getCode({ address: VERIFIER });
const sr = await done("ShaderPQStatus", await wallet.deployContract({ abi: S.abi, bytecode: S.bytecode.object, ...fees, args: [LIVE_TIMELOCK, guardAddr, keccak256(vcode)] }));
out.ShaderPQStatus = sr.contractAddress;

// 3. Prove the hardware-wallet path live: a wallet-style signTypedData + SLH-DSA executes a harmless read
//    (timelock.eta(0)) through the guard. Consumes guard nonce 0.
const probe = encodeFunctionData({ abi: TL, functionName: "eta", args: ["0x" + "00".repeat(32)] });
const block = await pub.getBlock();
const deadline = block.timestamp + 3600n;
const action = { target: LIVE_TIMELOCK, data: probe, nonce: 0n, deadline };
const actionTypes = { PQGuardAction: [{ name: "target", type: "address" }, { name: "data", type: "bytes" }, { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" }] };
const actionDigest = hashTypedData({ domain, primaryType: "PQGuardAction", types: actionTypes, message: action });
const onchainAction = await pub.readContract({ address: guardAddr, abi: G.abi, functionName: "actionDigest", args: [probe, 0n, deadline] });
if (onchainAction !== actionDigest) throw new Error("action digest differs from viem");
const ecdsaSig = await wallet.signTypedData({ domain, primaryType: "PQGuardAction", types: actionTypes, message: action });
await done("guardTypedDataProbe", await wallet.writeContract({ address: guardAddr, abi: G.abi, functionName: "execute",
  args: [probe, deadline, ecdsaSig, signPq(actionDigest, "shader/pq-guard/action/v1")], gas: 3_000_000n, ...fees }));

// 4. Queue the hand-off on the live timelock: setProposer(guard), public for 14 days, executable by anyone after.
const handoff = encodeFunctionData({ abi: TL, functionName: "setProposer", args: [guardAddr] });
await done("queueSetProposer", await wallet.writeContract({ address: LIVE_TIMELOCK, abi: TL, functionName: "queue", args: [LIVE_TIMELOCK, handoff, SALT], ...fees }));
const opId = await pub.readContract({ address: LIVE_TIMELOCK, abi: TL, functionName: "operationId", args: [LIVE_TIMELOCK, handoff, SALT] });
const eta = await pub.readContract({ address: LIVE_TIMELOCK, abi: TL, functionName: "eta", args: [opId] });
out.handoff = { target: LIVE_TIMELOCK, data: handoff, salt: SALT, operationId: opId, eta: eta.toString(),
  executeAfterUtc: new Date(Number(eta) * 1000).toISOString(), staleAfterUtc: new Date((Number(eta) + 14 * 86400) * 1000).toISOString() };
const rep = await pub.readContract({ address: out.ShaderPQStatus, abi: S.abi, functionName: "report" });
out.report = Object.fromEntries(Object.entries(rep).map(([k, v]) => [k, typeof v === "bigint" ? v.toString() : v]));
out.guardNonce = (await pub.readContract({ address: guardAddr, abi: G.abi, functionName: "nonce" })).toString();
writeFileSync(OUTFILE, JSON.stringify(out, null, 1));
console.log(JSON.stringify({ guard: guardAddr, status: out.ShaderPQStatus, handoff: out.handoff, report: out.report, guardNonce: out.guardNonce }, null, 1));
