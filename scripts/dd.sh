#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/reference.sh
goosew=toolchain/goose-to-wasm-v2026.6-2-linux-x64/bin/goosew
aot=toolchain/wtime/wtime-aot
rev=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
archive=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin "https://codeload.github.com/mewhhaha/dd/tar.gz/$rev" "$archive"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
tar -xzf "toolchain/$archive" --strip-components=1 -C "$stage" "dd-$rev/src"
src="$stage/src"
"$goosew" "$src/dd_storage_bench.goose" --target wasm-direct -O2 -o "$stage/native.wasm"
if "$aot" "$stage/native.wasm" --backend x64 -o "$stage/native" 2>"$stage/probe.log"; then
    echo "Unmodified DD probe now compiles. Reassess the blocked integration and run the native benchmark." >&2
    exit 1
fi
cat "$stage/probe.log" >&2
grep -Fq 'standalone executable import "env"::"sql_open"' "$stage/probe.log"
echo 'BLOCKED · unmodified DD adapter, env.sql_open. Testing only synchronous DD reference operations.'

# Leave the checkout and all synchronous operations untouched. Drop the asynchronous
# worker entry point from the test copy and keep the consumer's own open pragmas.
sed -i '/^thread_fn sql_worker()/,$d' "$src/dd_storage.goose"
echo 'fn db_drain_workers() { abort("async worker outside oracle scope"); }' >> "$src/dd_storage.goose"
sed -n '/^fn dd_db_open(/,$p' "$src/sqlite/host.goose" > "$stage/open.goose"
cat tests/dd/transport.goose "$stage/open.goose" > "$src/sqlite/host.goose"
cp tests/dd/consumer.goose "$src/consumer.goose"
"$goosew" "$src/consumer.goose" --target wasm-direct "${1:--O2}" -o out/dd.wasm
"$aot" out/dd.wasm --backend x64 -o out/dd-consumer
timeout 60 /usr/bin/python3 -B tests/gate.py reference
