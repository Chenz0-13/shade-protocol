#!/usr/bin/env bash
# Build the Stylus pool verifier wasm: cargo (wasm32-unknown-unknown, opt-level 3, LTO), then binaryen wasm-opt -O3
# lowering bulk-memory ops to loops and re-emitting with MVP features (+sign-ext, mutable-globals,
# nontrapping-float-to-int), because Stylus rejects the DataCount section that bulk memory brings in.
# Needs: rustup target wasm32-unknown-unknown, and wasm-opt (binaryen >= 118) on PATH or npx (npm package "binaryen").
set -euo pipefail
cd "$(dirname "$0")"
TARGET_DIR="${CARGO_TARGET_DIR:-target}"
cargo build --release --target wasm32-unknown-unknown --lib
IN="$TARGET_DIR/wasm32-unknown-unknown/release/pq_pool_stylus.wasm"
OUT="${1:-$TARGET_DIR/pq_pool_stylus.opt.wasm}"
WASM_OPT="$(command -v wasm-opt || echo "npx --yes -p binaryen wasm-opt")"
TMP="$OUT.step1"
$WASM_OPT -O3 --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int \
  --llvm-memory-copy-fill-lowering --strip-debug --strip-producers "$IN" -o "$TMP"
$WASM_OPT --mvp-features --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int -O3 "$TMP" -o "$OUT"
rm -f "$TMP"
echo "raw $(stat -c %s "$IN") B -> opt $(stat -c %s "$OUT") B: $OUT"
