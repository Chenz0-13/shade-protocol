#!/usr/bin/env bash
# Compare Solidity init bytecode, generated Poseidon/STARK sources, and the pinned Stylus
# wasm record to scripts/reproducible-build-manifest.json.
# Testnet only, unaudited. Does not regenerate the circuit.
# CHECK_BYTECODE=0 skips forge inspect. WRITE_MANIFEST=1 rewrites the manifest from this tree.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/scripts/reproducible-build-manifest.json"
cd "$ROOT"

SOURCES=(
  "contracts/evm/src/pq/pool/PoolPoseidon2.sol"
  "contracts/evm/src/pq/pool/PoolPoseidon2Code.sol"
  "contracts/evm/src/pq/pool/PoolStarkConsts.sol"
)
STYLUS_RECORD="provers/pq-stylus-verifier/results/deploy-46630.json"
POOL_WASM="${STYLUS_WASM:-provers/pq-pool-stylus/target/pq_pool_stylus.opt.wasm}"

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

keccak_hex() {
  # cast keccak hashes the hex payload when the argument is 0x-prefixed.
  local hex="$1"
  case "$hex" in
    0x*) ;;
    *) hex="0x$hex" ;;
  esac
  cast keccak "$hex"
}

json_escape() {
  python3 -c 'import json,sys; print(json.dumps(sys.stdin.read().strip()))' <<<"$1"
}

source_json() {
  python3 - "$ROOT" "${SOURCES[@]}" <<'PY'
import hashlib, json, sys
root = sys.argv[1]
out = {}
for rel in sys.argv[2:]:
    data = open(f"{root}/{rel}", "rb").read()
    out[rel] = hashlib.sha256(data).hexdigest()
print(json.dumps(out, indent=2))
PY
}

bytecode_json() {
  if [[ "${CHECK_BYTECODE:-1}" == "0" ]]; then
    echo "{}"
    return
  fi
  if ! command -v forge >/dev/null || ! command -v cast >/dev/null; then
    echo "forge and cast are required to hash bytecode (or set CHECK_BYTECODE=0)" >&2
    exit 1
  fi
  local evm="$ROOT/contracts/evm"
  python3 - "$evm" <<'PY'
import json, subprocess, sys
evm = sys.argv[1]
out = {}
for name in ("ShadePoolV2", "PoolStarkVerifier"):
    raw = subprocess.check_output(["forge", "inspect", name, "bytecode"], cwd=evm, text=True).strip()
    if not raw.startswith("0x"):
        raw = "0x" + raw
    digest = subprocess.check_output(["cast", "keccak", raw], text=True).strip()
    out[name] = digest
print(json.dumps(out, indent=2))
PY
}

stylus_pin() {
  python3 - "$ROOT/$STYLUS_RECORD" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
print(doc["verifier"]["wasmHash"])
PY
}

pool_wasm_hash() {
  if [[ -f "$ROOT/$POOL_WASM" ]]; then
    python3 - "$ROOT/$POOL_WASM" <<'PY'
import hashlib, sys
data = open(sys.argv[1], "rb").read()
print(hashlib.sha256(data).hexdigest())
PY
  else
    echo ""
  fi
}

if [[ "${WRITE_MANIFEST:-0}" == "1" ]]; then
  sources="$(source_json)"
  codes="$(bytecode_json)"
  pin="$(stylus_pin)"
  wasm="$(pool_wasm_hash)"
  python3 - "$MANIFEST" "$pin" "$wasm" "$POOL_WASM" "$sources" "$codes" <<'PY'
import json, sys
path, pin, wasm, wasm_path, sources, codes = sys.argv[1:]
doc = {
    "note": "Testnet only, unaudited. Hashes from contracts/evm/foundry.toml (solc 0.8.28, via_ir, optimizer 200).",
    "sourcesSha256": json.loads(sources),
    "initBytecodeKeccak": json.loads(codes),
    "stylus": {
        "milestone1Record": "provers/pq-stylus-verifier/results/deploy-46630.json",
        "milestone1WasmKeccak": pin,
        "poolWasmPath": wasm_path,
        "poolWasmSha256": wasm or None,
    },
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
print(f"wrote {path}")
PY
  exit 0
fi

fail=0
say() { printf '%s\n' "$1"; }

sources_now="$(source_json)"
python3 - "$MANIFEST" "$sources_now" <<'PY' || fail=1
import json, sys
manifest = json.load(open(sys.argv[1]))
now = json.loads(sys.argv[2])
ok = True
for path, digest in manifest["sourcesSha256"].items():
    got = now.get(path)
    if got != digest:
        print(f"source mismatch {path}: manifest {digest} tree {got}")
        ok = False
    else:
        print(f"source {path} {digest}")
sys.exit(0 if ok else 1)
PY

pin="$(stylus_pin)"
python3 - "$MANIFEST" "$pin" <<'PY' || fail=1
import json, sys
manifest = json.load(open(sys.argv[1]))
got = sys.argv[2]
want = manifest["stylus"]["milestone1WasmKeccak"]
if got.lower() != want.lower():
    print(f"milestone-1 wasm mismatch: record {got} manifest {want}")
    sys.exit(1)
print(f"milestone-1 wasm {want}")
PY

wasm="$(pool_wasm_hash)"
python3 - "$MANIFEST" "$wasm" "$POOL_WASM" <<'PY' || fail=1
import json, sys
manifest = json.load(open(sys.argv[1]))
got, path = sys.argv[2], sys.argv[3]
want = manifest["stylus"].get("poolWasmSha256")
if not got:
    print(f"pool stylus wasm not built ({path}); activation on 46630 is paused")
    if want:
        print(f"manifest expected {want}")
        sys.exit(1)
    sys.exit(0)
if want and got != want:
    print(f"pool wasm mismatch: built {got} manifest {want}")
    sys.exit(1)
print(f"pool stylus wasm sha256 {got}")
PY

if [[ "${CHECK_BYTECODE:-1}" != "0" ]]; then
  codes="$(bytecode_json)"
  python3 - "$MANIFEST" "$codes" <<'PY' || fail=1
import json, sys
manifest = json.load(open(sys.argv[1]))
now = json.loads(sys.argv[2])
ok = True
for name, digest in manifest["initBytecodeKeccak"].items():
    got = now.get(name, "")
    if got.lower() != digest.lower():
        print(f"bytecode mismatch {name}: manifest {digest} built {got}")
        ok = False
    else:
        print(f"bytecode {name} {digest}")
sys.exit(0 if ok else 1)
PY
fi

if [[ "$fail" != "0" ]]; then
  say "reproducible build check failed"
  exit 1
fi
say "reproducible build check passed"
