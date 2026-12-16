import { hashTypedData, type Address, type Hex } from "viem";

/**
 * EIP-712 typed data for ShaderPQGuard (contracts/evm/src/pq/ShaderPQGuard.sol), so a hardware wallet can sign the
 * ECDSA half with eth_signTypedData_v4 and show what it is approving. The SLH-DSA key signs the same digest
 * (guardDigest) with context "shader/pq-guard/action/v1" or "shader/pq-guard/key-proof/v1".
 */
export const GUARD_DOMAIN_NAME = "ShaderPQGuard";
export const GUARD_DOMAIN_VERSION = "2";
export const GUARD_ACTION_CONTEXT = "shader/pq-guard/action/v1";
export const GUARD_KEY_PROOF_CONTEXT = "shader/pq-guard/key-proof/v1";

const ACTION_TYPES = {
  PQGuardAction: [
    { name: "target", type: "address" },
    { name: "data", type: "bytes" },
    { name: "nonce", type: "uint256" },
    { name: "deadline", type: "uint256" },
  ],
} as const;

const KEY_PROOF_TYPES = {
  PQGuardKeyProof: [
    { name: "ecdsaKey", type: "address" },
    { name: "pqPublicKey", type: "bytes" },
    { name: "verifier", type: "address" },
  ],
} as const;

function domain(chainId: number, guard: Address) {
  return { name: GUARD_DOMAIN_NAME, version: GUARD_DOMAIN_VERSION, chainId, verifyingContract: guard } as const;
}

/** Typed data for one guard action. target is always the guard's timelock; data is the timelock call. */
export function guardActionTypedData(p: {
  chainId: number;
  guard: Address;
  timelock: Address;
  data: Hex;
  nonce: bigint;
  deadline: bigint;
}) {
  return {
    domain: domain(p.chainId, p.guard),
    types: ACTION_TYPES,
    primaryType: "PQGuardAction" as const,
    message: { target: p.timelock, data: p.data, nonce: p.nonce, deadline: p.deadline },
  };
}

/** Typed data a new PQ key signs (with SLH-DSA) to prove possession when it is installed. */
export function guardKeyProofTypedData(p: {
  chainId: number;
  guard: Address;
  ecdsaKey: Address;
  pqPublicKey: Hex;
  verifier: Address;
}) {
  return {
    domain: domain(p.chainId, p.guard),
    types: KEY_PROOF_TYPES,
    primaryType: "PQGuardKeyProof" as const,
    message: { ecdsaKey: p.ecdsaKey, pqPublicKey: p.pqPublicKey, verifier: p.verifier },
  };
}

/** The 32-byte digest both keys sign. Equals guard.actionDigest / guard.keyProofDigest on chain. */
export function guardDigest(
  typed: ReturnType<typeof guardActionTypedData> | ReturnType<typeof guardKeyProofTypedData>,
): Hex {
  return hashTypedData(typed as Parameters<typeof hashTypedData>[0]);
}
