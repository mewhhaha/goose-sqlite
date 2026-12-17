#!/usr/bin/env bash
# Separate private-repository interop gate. Never accept a live data directory.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-restart.sh /path/to/goose-linux /path/to/pinned-stock/dd_server}
stock=${2:?a verified stock DD executable is required}
echo "38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179  $stock" | sha256sum -c -
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive 5a66fd24474949f6e892d2d2bd07352cfe92c3c8 | tar -xf - -C "$stage"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
(cd vendor/goose-linux && sha256sum --quiet -c SHA256SUMS)
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
source scripts/reference.sh
rev=ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae
archive=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin "https://codeload.github.com/mewhhaha/dd/tar.gz/$rev" "$archive"
tar -xzf "toolchain/$archive" -C "$stage" "dd-$rev/src"
mkdir -p out "$stage/build"
cp "toolchain/$archive" "$stage/build/dd.tar.gz"
scriptw=836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892
pin "https://codeload.github.com/mewhhaha/scriptw/tar.gz/cb962733e4f40def15579b6a2e6d3d95ac45300f" "$scriptw"
cp "toolchain/$scriptw" "$stage/build/$scriptw.tar.gz"
native=f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512
pin "https://codeload.github.com/mewhhaha/wtime/tar.gz/b7bbde582cb0343fb404662cf60cf46708744858" "$native"
cp "toolchain/$native" "$stage/build/$native.tar.gz"
for file in toolchain/linux/*.tar.gz; do
    if [[ -f "$file" ]]; then cp "$file" "$stage/build/"; fi
done
for opt in -O0 -O2; do
    GOOSEW_DAEMON=0 /usr/bin/python3 -B scripts/dd_link.py "$stage/dd-$rev/src" "$opt"
    PYTHONPATH="$stage/integration" timeout 120 /usr/bin/python3 -B tests/dd_restart.py "$stock"
    echo "PASS $opt · stock DD restart after candidate SQL publication and rollback"
    PYTHONPATH="$stage/integration" timeout 120 /usr/bin/python3 -B tests/dd_service.py "$stock"
    echo "PASS $opt · stock DD KV routing and cache rebuild"
    PYTHONPATH="$stage/integration" GOOSEW_DAEMON=0 GOOSE_OPT="$opt" timeout 360 /usr/bin/python3 -B tests/dd_native.py "$stock"
    echo "PASS $opt · composed native public loop with a Goose-created control database"
done
