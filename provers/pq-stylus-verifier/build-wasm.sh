#!/usr/bin/env bash
# Build the Stylus verifier wasm: cargo (wasm32-unknown-unknown, opt-level z, LTO) then binaryen wasm-opt -Oz
# with MVP features only (rustc's default wasm features include reference-types encodings Stylus rejects).
# Needs: rustup target wasm32-unknown-unknown, and wasm-opt on PATH or npx (npm package "binaryen").
set -euo pipefail
cd "$(dirname "$0")"
TARGET_DIR="${CARGO_TARGET_DIR:-target}"
cargo build --release --target wasm32-unknown-unknown --lib
IN="$TARGET_DIR/wasm32-unknown-unknown/release/pq_stylus_verifier.wasm"
OUT="${1:-$TARGET_DIR/pq_stylus_verifier.opt.wasm}"
WASM_OPT="$(command -v wasm-opt || echo "npx --yes -p binaryen wasm-opt")"
$WASM_OPT -Oz --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int \
  --strip-debug --strip-producers "$IN" -o "$OUT"
echo "raw $(stat -c %s "$IN") B -> opt $(stat -c %s "$OUT") B: $OUT"
