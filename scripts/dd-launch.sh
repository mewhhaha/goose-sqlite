#!/usr/bin/env bash
# Separate full-server negative control. Materialize the pinned Linux host
# from an authorized checkout without running code from its working tree.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-launch.sh /path/to/goose-linux}
rev=70e3f7ca6e51b432f5c70eea2161cc67326dadae
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive "$rev" | tar -xf - -C "$stage"
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
cmp vendor/dd-abi/sql_abi.py "$stage/integration/sql_abi.py"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
# The Linux harness verifies all archive hashes, including cached inputs.
mkdir -p "$stage/build"
dd=toolchain/abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f "$dd" ]]; then cp "$dd" "$stage/build/dd.tar.gz"; fi
for archive in toolchain/linux/*.tar.gz; do
    if [[ -f "$archive" ]]; then cp "$archive" "$stage/build/"; fi
done
cd "$stage"
for opt in -O0 -O2; do
    GOOSE_OPT="$opt" GOOSEW_DAEMON=0 /usr/bin/python3 -B integration/full_dd.py --check-blocker
done
