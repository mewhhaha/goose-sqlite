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
echo 'BLOCKED · unmodified DD adapter, env.sql_open. Testing synchronous stock reference and opt-in rollback KV, Memory and cache separately.'

# Test opt-in state integration in a fresh source tree. Reuse the pinned
# storage struct, DD crypto, public wrappers and the exact same call trace.
kv="$stage/kv"
mkdir -p "$kv/platform"
cp "$src/platform/ascii.goose" "$kv/platform/"
cp "$src/dd_common.goose" tests/dd/group_trace.goose "$kv"
cp -R sqlite sqlite.goose vendor/goose-linux/src/linux "$src/dd_crypto.goose" tests/dd/{state_trace,state_candidate}.goose "$kv"
{
    cat tests/dd/candidate.goose
    /usr/bin/python3 -B tests/dd/group_source.py "$src/dd_storage.goose"
    sed -n '/^fn state_mem_commit(/,/^}/p; /^fn now_unix_ms(/,/^}/p; /^root struct DdStorage {/,/^}/p; /^fn state_kv_put(/,/^}/p; /^fn state_kv_delete(/,/^}/p' "$src/dd_storage.goose"
} > "$kv/dd_storage.goose"
(cd vendor/goose-linux && sha256sum -c SHA256SUMS)
BUILD_OUT="$PWD/toolchain/linux" GOOSE_OPT="${1:--O2}" /usr/bin/python3 vendor/goose-linux/build.py "$kv/state_candidate.goose"
cp toolchain/linux/state_candidate.elf out/state-candidate

# Leave the checkout and all synchronous operations untouched. Drop the asynchronous
# worker entry point from the test copy and keep the consumer's own open pragmas.
sed -i '/^thread_fn sql_worker()/,$d' "$src/dd_storage.goose"
echo 'fn db_drain_workers() { abort("async worker outside oracle scope"); }' >> "$src/dd_storage.goose"
sed -n '/^fn dd_db_open(/,$p' "$src/sqlite/host.goose" > "$stage/open.goose"
cat tests/dd/transport.goose "$stage/open.goose" > "$src/sqlite/host.goose"
cp tests/dd/{state_trace,group_trace}.goose "$src"
cp tests/dd/consumer.goose "$src/consumer.goose"
"$goosew" "$src/consumer.goose" --target wasm-direct "${1:--O2}" -o out/dd.wasm
"$aot" out/dd.wasm --backend x64 -o out/dd-consumer
timeout 60 /usr/bin/python3 -B tests/gate.py reference
timeout 60 /usr/bin/python3 -B tests/gate.py dd-candidate
timeout 60 /usr/bin/python3 -B tests/gate.py wal-copy
if [[ -n "${2:-}" ]]; then
    /usr/bin/python3 -B tests/state_metrics.py "$kv/state_candidate.goose" "$2"
fi
