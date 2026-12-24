#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p out toolchain

# Match DD's Linux toolchain. Override either executable for local builds.
fetch() {
    local url="$1" digest="$2" dest="$3"
    local archive="toolchain/$digest.tar.gz"
    local input="$archive"
    if [[ ! -f "$input" ]]; then
        # Retry transient release-host failures. Only cache verified bytes.
        input="$archive.tmp"
        curl -fsSL --retry 3 --connect-timeout 15 --max-time 90 --retry-max-time 180 \
            "$url" -o "$input"
    fi
    echo "$digest  $input" | sha256sum --check --status || {
        echo "Checksum mismatch for $input" >&2
        exit 1
    }
    if [[ "$input" != "$archive" ]]; then mv "$input" "$archive"; fi
    mkdir -p "$dest"
    tar -xzf "$archive" -C "$dest"
}

if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "This build script targets Linux x86-64." >&2
    exit 1
fi
pkg=goose-to-wasm-v2026.6-24-linux-x64
if [[ -z "${GOOSEW:-}" ]]; then
    if [[ ! -x "toolchain/$pkg/bin/goosew" ]]; then
        if [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
            ln -sfn "$HOME/.local/opt/$pkg" "toolchain/$pkg"
        else
            fetch "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-24/$pkg.tar.gz" \
                f7b77b426273f05e1e5e1770f23d1cf6910ba47cdbbda015a4072328cbe762d3 toolchain
        fi
    fi
    GOOSEW="toolchain/$pkg/bin/goosew"
fi
wtime_ver=v0.18.49
wtime_archive_sha=45331d3b59638376a4e8fbab36d19c5b4e5d96658571aa63c13a125261ff4747
wtime_bin_sha=1e6ac0618291df08b2aea598b66fed90938ed16aafa32809ecf41c3b90c2db5c
if [[ -z "${WTIME_AOT:-}" ]]; then
    if [[ ! -x "toolchain/wtime/wtime-aot" ]] || ! echo "$wtime_bin_sha  toolchain/wtime/wtime-aot" | sha256sum --check --status; then
        rm -f toolchain/wtime/wtime-aot
        if [[ -x "$HOME/.local/opt/wtime-$wtime_ver/wtime-aot" ]] && echo "$wtime_bin_sha  $HOME/.local/opt/wtime-$wtime_ver/wtime-aot" | sha256sum --check --status; then
            mkdir -p toolchain/wtime
            ln -sfn "$HOME/.local/opt/wtime-$wtime_ver/wtime-aot" toolchain/wtime/wtime-aot
        else
            fetch "https://github.com/mewhhaha/wtime/releases/download/$wtime_ver/wtime-aot-$wtime_ver-x86_64-unknown-linux-gnu.tar.gz" \
                "$wtime_archive_sha" toolchain/wtime
        fi
        echo "$wtime_bin_sha  toolchain/wtime/wtime-aot" | sha256sum --check --status || {
            echo "Checksum mismatch for toolchain/wtime/wtime-aot" >&2
            exit 1
        }
    fi
    WTIME_AOT=toolchain/wtime/wtime-aot
fi

build() {
    local source="$1" name="$2"
    shift 2
    "$GOOSEW" "$source" --check
    "$GOOSEW" "$source" --target wasm-direct --wasm-memory64 --wasm-fixed-regions --wasm-max-pages 65536 -O2 "$@" -o "out/$name.wasm"
    "$WTIME_AOT" "out/$name.wasm" --backend x64 --guard-pages -o "out/$name"
}

build main.goose goose-sqlite "$@"
build example.goose example "$@"
build replay_example.goose replay-example "$@"
build wal_example.goose wal-example "$@"

# Exercise the public API at payload sizes beyond Linux's argv limit.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -R sqlite sqlite.goose tests/writer_limits.goose "$stage"
build "$stage/writer_limits.goose" writer-limits "$@"
