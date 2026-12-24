#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -R sqlite sqlite.goose tests/transaction/drive.goose "$stage"
toolchain/goose-to-wasm-v2026.6-24-linux-x64/bin/goosew "$stage/drive.goose" \
    --target wasm-direct --wasm-memory64 --wasm-fixed-regions --wasm-max-pages 65536 "$@" -o out/drive.wasm
toolchain/wtime/wtime-aot out/drive.wasm --backend x64 --guard-pages -o out/drive
