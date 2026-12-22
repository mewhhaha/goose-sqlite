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
pkg=goose-to-wasm-v2026.6-13-linux-x64
if [[ -z "${GOOSEW:-}" ]]; then
    if [[ ! -x "toolchain/$pkg/bin/goosew" ]]; then
        if [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
            ln -sfn "$HOME/.local/opt/$pkg" "toolchain/$pkg"
        else
            fetch "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-13/$pkg.tar.gz" \
                45a83e203fb17405bcb92fba7d3a70066d9185286fd5cd20a0077dd0d89ac7b2 toolchain
        fi
    fi
    GOOSEW="toolchain/$pkg/bin/goosew"
fi
wtime_ver=v0.18.31
wtime_archive_sha=b310dfcad729d5c4c0cdd16c469e18792bfd7e09777293b744f2e0bacb71d17e
wtime_bin_sha=b9bbd351788a2950c55a7fa461ae84d739cc724e176c956999ea471b452260f1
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
    "$GOOSEW" "$source" --target wasm-direct --wasm-memory64 --wasm-max-pages 65536 -O2 "$@" -o "out/$name.wasm"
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
