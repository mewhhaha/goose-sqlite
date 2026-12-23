#!/usr/bin/env bash
# Separate full-server negative control. Materialize the pinned Linux host
# from an authorized checkout without running code from its working tree.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-launch.sh /path/to/goose-linux}
rev=c6348487bc70e2c8dc7ffdc90ca4d861c0dffa72
grep -Fq "mewhhaha/goose-linux at $rev" vendor/goose-linux/README.md || {
    echo "dd-launch.sh rev ($rev) disagrees with vendor/goose-linux/README.md" >&2
    exit 1
}
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive "$rev" | tar -xf - -C "$stage"
(cd vendor/goose-linux && sha256sum --quiet -c SHA256SUMS)
cmp vendor/goose-linux/build.py "$stage/build.py"
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
cmp vendor/dd-abi/sql_abi.py "$stage/integration/sql_abi.py"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
# The Linux harness verifies all archive hashes, including cached inputs.
mkdir -p "$stage/build" out
dd=toolchain/abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f "$dd" ]]; then cp "$dd" "$stage/build/dd.tar.gz"; fi
for archive in toolchain/linux/*.tar.gz; do
    if [[ -f "$archive" ]]; then cp "$archive" "$stage/build/"; fi
done
scriptw=836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892
if [[ -f "toolchain/$scriptw" ]]; then cp "toolchain/$scriptw" "$stage/build/$scriptw.tar.gz"; fi
for opt in -O0 -O2; do
    (cd "$stage" && GOOSE_OPT="$opt" GOOSEW_DAEMON=0 /usr/bin/python3 -B integration/full_dd.py --check-blocker)
    GOOSEW_DAEMON=0 /usr/bin/python3 -B scripts/dd_server.py --linux "$stage" "$opt"
done
