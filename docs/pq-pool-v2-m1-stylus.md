# PQ step 5, milestone 1: Stylus verifier for the fixed Plonky3 statement

Branch: pq/s5-pool-v2 (on pq/s4-plonky3). Status: **blocked on chain policy**. The verifier is built and deployed on 46630 but cannot be activated.

## What was built

- **provers/pq-stylus-verifier**: a no_std Stylus program (raw vm_hooks host I/O, no stylus-sdk) that verifies the step-4 statement.
  - Statement: KoalaBear base field, ext5 challenge field, FRI with log_blowup 4, 44 queries, 16 PoW bits, arity 2^3, cap 0. Plonky3 reports 103 proven bits (LDR) and 128 conjectured.
  - Keccak-256 goes through the native_keccak256 host I/O.
  - Calldata is the postcard proof with no selector. The program returns abi true or reverts with empty data. Traces above 2^16 rows are rejected.
- **FixedShapeAir**: the only change from the generic p3-uni-stark verifier.
  - The generic verifier evaluates the whole AIR symbolically on every call, about 145M of its roughly 180M wasm instructions in step 4. It does this only to size the quotient and check next-row reads.
  - The wrapper hands that symbolic pass a degree-3 stand-in with the same answers. The real constraints are still checked by the verifier folder.
  - Tests pin that the stand-in gives the same quotient chunk count and next-row reads as the real AIR, at 2^6 to 2^16 rows.
  - The tests also check that the fixtures (N=1 and N=64) verify under both the wrapper and the stock verifier, and that truncated, empty and every sampled bit-flipped proof is rejected.
- **Portable builds**: Plonky3 is now a git dependency pinned to rev 0d803737 in both crates, with no absolute paths.
  - build-wasm.sh runs cargo (wasm32-unknown-unknown, opt-level z, LTO, panic abort) and then binaryen wasm-opt -Oz with MVP features.
  - rustc's default wasm output uses reference-types call_indirect encodings, which fail MVP validation.
  - The build is reproducible: a rebuild is byte-identical to the deployed wasm (keccak 0x1e0a1a56…bcdf).
- **contracts/evm/src/pq/StylusVerifyProbe.sol**: a measurement helper that reports the gas a forwarded call uses. It has two forge tests.

## Size against limits (measured)

| item | bytes | 46630 limit |
|---|---|---|
| cargo wasm | 249,523 | |
| after wasm-opt -Oz | 203,762 | MaxWasmSize 256 KiB (ArbOS 60+ default; this chain reports ArbOS 61) |
| brotli-11 + EFF00000 prefix (on-chain code) | 74,111 | max code size 98,304 (probed with eth_estimateGas: 96 KiB+1 is rejected) |

- It fits as **one classic Stylus program**, so no fragment split is needed.
- The chain also allows up to 4 fragments (getMaxStylusContractFragments = 4).
- The binary has no float ops. Its imports are native_keccak256, read_args, write_result and pay_for_memory_grow.

## Deployment on 46630 (testnet)

- **Verifier program code**: 0x2CA829c501f13D41fA041f91C6dCF12D99243452
  - Deploy tx: 0x54a05612e91e54f81e6e1fb57c04ef6ba6cc883f69b10166ca0037ff3aa4d750
  - Gas: 16,086,444
- **Minimal 196-byte control program** (no-op entrypoint): 0xf3f1f25A40b64074909df300DcA72cbE240dB995
  - Deploy tx: 0x66723f8fb0f38ebcf17874995f4c69cab86eaaeb6c7eebe3351080ed17ebc117
  - Gas: 85,108
- **ArbWasm.activateProgram reverts with empty data for both programs**, even the trivial one, so the cause is not our wasm.
  - Cause: ArbWasm.activationGas() = 2^64-1 on 46630, and on Arbitrum Sepolia too.
  - Nitro burns that amount up front in ActivateProgram ("raise to deter DOS or block activations entirely").
  - This matches Arbitrum's notice "Temporary pause on new Stylus activations" (Security Council emergency action, 2 Oct 2026). There, activation is paused while calls to already-active programs continue.
  - 46630 is an Orbit chain whose owner is 0x51E1537e3462217f0Db1eb74D27Cc80cA0e3eCa4, and it has the same setting.
- **There is no permissionless path.** The activator allowlist only exists from ArbOS 70, and this chain runs ArbOS 61.
- So **real Stylus verify gas cannot be measured on 46630 today.**
- The modelled estimate from step 4 still stands: about 0.6–1.8M execution gas, which sits under the EIP-7623 calldata floor.

## Options

1. **Solidity verifier for the same fixed statement.** This is the only way to verify on 46630 now. Stage A and step 4 modelled about 6–8M gas per batch, so roughly 120k per withdrawal at N=64 and 33k at N=256, plus state work.
   - Pool v2's timelock-swappable verifier slot lets it move to the Stylus program once activations reopen.
2. **Ask the 46630 operator** to activate this codehash or lower activationGas. This is a chain-owner action.
3. **Local Nitro dev node** with activation enabled, to measure real Stylus gas off-chain. It needs docker, which is not on this box.

Milestone 2 (the real withdraw AIR) does not depend on which verifier is chosen.
