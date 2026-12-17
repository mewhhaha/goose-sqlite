#!/usr/bin/env bash
# L64 with the current committed SQLite provider. No consumer checkout edits.
set -euo pipefail
umask 077
if [[ $# != 4 ]]; then
    echo 'usage: scripts/dd-ordinary.sh fast|release linux-checkout codecs-checkout https-checkout' >&2
    exit 2
fi
case "$1" in fast) export GOOSE_OPT=-O0;; release) export GOOSE_OPT=-O2;; *) exit 2;; esac
export GOOSEW_DAEMON=0
linux=$(realpath "$2")
codecs=$(realpath "$3")
https=$(realpath "$4")
cd "$(dirname "$0")/.."
root=$PWD
rev=$(git rev-parse HEAD)
host=d78b4fc01e952ba6a52c4a81b626f8e066280026
codec=b977cc48401b846c7ec8af09178c741ec7e1a21c
web=bd0a340167ffc76c9d51b53e12c6bd4bc18a96f8
git -C "$linux" cat-file -e "$host^{commit}"
git -C "$codecs" cat-file -e "$codec^{commit}"
git -C "$https" cat-file -e "$web^{commit}"
echo "DD ordinary $GOOSE_OPT sqlite=$rev linux=$host codecs=$codec https=$web"
test "$(node --version)" = v24.22.3
source scripts/reference.sh
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
git -C "$linux" archive "$host" | tar -x -C "$stage"
grep -Fx "CODECS = \"$codec\"" "$stage/integration/codec_registration.py"
grep -Fx "HTTPS = \"$web\"" "$stage/integration/http_registration.py"
owner="$stage/integration/sql_registration.py"
old=e4ea4e3967176015a63e4f3bede4fece5210f8de
grep -Fx "OWNER = \"$old\"" "$owner"
sed -i "s/^OWNER = \"$old\"$/OWNER = \"$rev\"/" "$owner"
grep -Fx "OWNER = \"$rev\"" "$owner"
# Linux checks the same hashes on cache hits and downloads.
mkdir -p "$stage/build"
for path in toolchain/linux/*.tar.gz; do
    if [[ -f "$path" ]]; then cp "$path" "$stage/build/"; fi
done
dd=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f toolchain/$dd ]]; then cp toolchain/$dd "$stage/build/dd.tar.gz"; fi
for h in 836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892 f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512; do
    if [[ -f toolchain/$h ]]; then cp "toolchain/$h" "$stage/build/$h.tar.gz"; fi
done
cd "$stage"
/usr/bin/python3 -B integration/full_dd_native.py "$root" "$codecs" --https "$https" --persist --deployment
