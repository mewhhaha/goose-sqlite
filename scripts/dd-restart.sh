#!/usr/bin/env bash
# Separate private-repository interop gate. Never accept a live data directory.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-restart.sh /path/to/goose-linux /path/to/pinned-stock/dd_server}
stock=${2:?a verified stock DD executable is required}
echo "38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179  $stock" | sha256sum -c -
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive 5feeed18802339a221a19d7f07b21a36b209bcb3 | tar -xf - -C "$stage"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
(cd vendor/goose-linux && sha256sum --quiet -c SHA256SUMS)
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
source scripts/reference.sh
rev=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
archive=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin "https://codeload.github.com/mewhhaha/dd/tar.gz/$rev" "$archive"
tar -xzf "toolchain/$archive" -C "$stage" "dd-$rev/src"
mkdir -p out
for opt in -O0 -O2; do
    GOOSEW_DAEMON=0 /usr/bin/python3 -B scripts/dd_link.py "$stage/dd-$rev/src" "$opt"
    PYTHONPATH="$stage/integration" timeout 120 /usr/bin/python3 -B tests/dd_restart.py "$stock"
    echo "PASS $opt · stock DD restart after candidate SQL publication and rollback"
done
