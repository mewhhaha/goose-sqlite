#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
(cd vendor/goose-linux && sha256sum -c SHA256SUMS)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -R sqlite sqlite.goose vendor/goose-linux/src/linux tests/linux/{shard_io,wal_read,wal_write}.goose "$stage"
BUILD_OUT="$PWD/toolchain/linux" GOOSE_OPT="${1:--O2}" /usr/bin/python3 vendor/goose-linux/build.py "$stage/shard_io.goose" "$stage/wal_read.goose" "$stage/wal_write.goose"
cp toolchain/linux/shard_io.elf out/shard-io
cp toolchain/linux/wal_read.elf out/wal-read
cp toolchain/linux/wal_write.elf out/wal-write
