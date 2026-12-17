#!/usr/bin/env bash
# Linux's registered native driver needs a private Linux checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
linux=${1:?usage: scripts/dd-registered.sh /path/to/goose-linux [--check-blocker]}
mode=${2:-}
[[ -z "$mode" || "$mode" = --check-blocker ]] || exit 2
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
git -C "$linux" archive 5e710baf615d9a952e5b0ee79dc5b69b424b8e49 | tar -xf - -C "$stage"
cmp vendor/dd-abi/sql_abi.tsv "$stage/integration/sql_abi.tsv"
cmp vendor/dd-abi/sql_abi.py "$stage/integration/sql_abi.py"
(cd vendor/dd-abi && sha256sum -c SHA256SUMS)
mkdir "$stage/build"
for input in toolchain/linux/*.tar.gz; do
    if [[ -f "$input" ]]; then cp "$input" "$stage/build/"; fi
done
for digest in 836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892 f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512; do
    if [[ -f "toolchain/$digest" ]]; then cp "toolchain/$digest" "$stage/build/$digest.tar.gz"; fi
done
dd=toolchain/abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f "$dd" ]]; then cp "$dd" "$stage/build/dd.tar.gz"; fi
/usr/bin/python3 -B scripts/dd_registered.py "$stage/integration"
for opt in -O0 -O2; do
    GOOSE_OPT="$opt" GOOSEW_DAEMON=0 /usr/bin/python3 -B "$stage/integration/full_dd_native.py" ${mode:+"$mode"} "$PWD"
done
