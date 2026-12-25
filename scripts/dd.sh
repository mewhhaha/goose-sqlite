#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/reference.sh
goosew=toolchain/goose-to-wasm-v2026.6-25-linux-x64/bin/goosew
aot=toolchain/wtime/wtime-aot
rev=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
archive=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin "https://codeload.github.com/mewhhaha/dd/tar.gz/$rev" "$archive"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
tar -xzf "toolchain/$archive" --strip-components=1 -C "$stage" "dd-$rev/src" "dd-$rev/scripts/prepare-scriptw.py"
src="$stage/src"
/usr/bin/python3 -B scripts/dd_inventory.py "$src"
# The same slice argument has different Wasm lowering by memory model.
# The returned handle owns database state. Require the pinned link blocker
# explicitly until a DD-compatible database owner is available.
probe_dd_import() {
    local mode=$1 params=$2 opt=$3
    shift 3
    local module="$stage/$mode.wasm" output="$stage/$mode" log="$stage/$mode.log"
    "$goosew" "$src/dd_storage_bench.goose" --target wasm-direct "$opt" "$@" -o "$module"
    test -s "$module"
    local status=0
    "$aot" "$module" --backend x64 -o "$output" 2>"$log" || status=$?
    cat "$log" >&2
    if [[ "$status" != 4 || -e "$output" ]] ||
       ! grep -Fq "standalone executable import \"env\"::\"sql_open\" (FuncType { params: [$params], results: [I64] }) is not supported" "$log"; then
        echo "Unexpected DD $mode link result. Reassess the blocker and run the native benchmark if linked." >&2
        exit 1
    fi
    echo "BLOCKED · unmodified DD $mode env.sql_open. No candidate executable."
}
probe_dd_import memory32 I64 "${1:--O2}"
probe_dd_import memory64 'I64, I64' "${1:--O2}" --wasm-memory64 --wasm-fixed-regions --wasm-max-pages 65536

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
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
/usr/bin/python3 -B scripts/dd_link.py "$src" "${1:--O2}"
scriptw=cb962733e4f40def15579b6a2e6d3d95ac45300f
digest=836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892
pin "https://codeload.github.com/mewhhaha/scriptw/tar.gz/$scriptw" "$digest"
compiler="$PWD/toolchain/$digest"
(cd "$stage" && /usr/bin/python3 -B scripts/prepare-scriptw.py "$compiler" "$scriptw")
GOOSEW_DAEMON=0 /usr/bin/python3 -B scripts/dd_server.py "$stage/out/scriptw-$scriptw" "$goosew" "${1:--O2}"
BUILD_OUT="$PWD/toolchain/linux" GOOSE_OPT="${1:--O2}" /usr/bin/python3 vendor/goose-linux/build.py "$kv/state_candidate.goose"
cp toolchain/linux/state_candidate.elf out/state-candidate

source scripts/dd_stock.sh
build_stock_consumer "$stage" out "${1:--O2}"
timeout 60 /usr/bin/python3 -B tests/gate.py reference
timeout 60 /usr/bin/python3 -B tests/gate.py dd-candidate
timeout 60 /usr/bin/python3 -B tests/gate.py dd-sql
timeout 60 /usr/bin/python3 -B tests/dd_current_kv.py out/dd-sql
timeout 90 /usr/bin/python3 -B tests/gate.py dd-write
timeout 60 /usr/bin/python3 -B tests/gate.py dd-observer
timeout 60 /usr/bin/python3 -B tests/gate.py dd-checkpoint
timeout 90 /usr/bin/python3 -B tests/gate.py dd-reuse
timeout 90 /usr/bin/python3 -B tests/gate.py dd-survivor
timeout 60 /usr/bin/python3 -B tests/gate.py dd-deploy
timeout 90 /usr/bin/python3 -B tests/gate.py dd-provision
timeout 90 /usr/bin/python3 -B tests/gate.py dd-storage
timeout 90 /usr/bin/python3 -B tests/gate.py dd-bootstrap
timeout 60 /usr/bin/python3 -B tests/gate.py dd-cache
timeout 90 /usr/bin/python3 -B tests/gate.py dd-window
timeout 90 /usr/bin/python3 -B tests/gate.py dd-grouped-kv
timeout 90 /usr/bin/python3 -B tests/gate.py dd-scatter
timeout 90 /usr/bin/python3 -B tests/gate.py dd-ranges
timeout 90 /usr/bin/python3 -B tests/gate.py dd-split
timeout 90 /usr/bin/python3 -B tests/gate.py dd-raw
timeout 90 /usr/bin/python3 -B tests/gate.py dd-tree
timeout 90 /usr/bin/python3 -B tests/gate.py dd-recycle
timeout 60 /usr/bin/python3 -B tests/gate.py wal-copy
if [[ -n "${2:-}" ]]; then
    /usr/bin/python3 -B tests/state_metrics.py "$kv/state_candidate.goose" "$2"
fi
