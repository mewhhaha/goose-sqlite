#!/usr/bin/env bash
# Rebuild only the ordinary server, then exercise zero-frame list reads.
set -euo pipefail
umask 077
if [[ $# != 5 ]];then
    echo 'usage: scripts/dd-sidecars.sh fast|release linux codecs https pinned-stock-dd' >&2
    exit 2
fi
case "$1" in
    release) export GOOSE_OPT=-O2 ;;
    fast) export GOOSE_OPT=-O0 ;;
    *) exit 2 ;;
esac
case "${DD_SIDECAR_REPEAT:-0}" in
    0) options=() ;;
    1) options=(--repeat) ;;
    *) exit 2 ;;
esac
export GOOSEW_DAEMON=0
linux=$(realpath "$2")
codecs=$(realpath "$3")
https=$(realpath "$4")
stock=$(realpath "$5")
cd "$(dirname "$0")/.."
root=$PWD
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
before=f729acc78dec2901a3393ba53cc2dd1637f927a5
host=1d0d203a643abe5cec465d19d623fd67ed24c137
codec=eda743b860182a4c4433940cc51680aa1b00bca0
web=5e8e85621f8328757f691698e4cc4079d33e3c1e
test "$(node --version)" = v24.22.3
git -C "$codecs" cat-file -e "$codec^{commit}"
git -C "$https" cat-file -e "$web^{commit}"
git -C "$linux" archive "$host" |tar -x -C "$stage"
grep -Fx "CODECS = \"$codec\"" "$stage/integration/codec_registration.py"
grep -Fx "HTTPS = \"$web\"" "$stage/integration/http_registration.py"

# A private index in a throwaway clone keeps even the worktree unchanged.
src=$stage/provider
git clone -q --no-hardlinks --no-checkout "$root" "$src"
git -C "$src" read-tree "$before"
git -C "$src" apply --cached --unidiff-zero "$root/benchmarks/dd-reads/sidecar-names.patch"
candidate=$(git -C "$src" write-tree)
test "$candidate" = 8886a106b19ab42415441c2580a10557b2f7ac68
mkdir -p "$stage/build"
for f in toolchain/linux/*.tar.gz;do
    if [[ -f $f ]];then cp "$f" "$stage/build/";fi
done
dd=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
if [[ -f toolchain/$dd ]];then cp "toolchain/$dd" "$stage/build/dd.tar.gz";fi
for h in 836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892 f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512;do
    if [[ -f toolchain/$h ]];then cp "toolchain/$h" "$stage/build/$h.tar.gz";fi
done
source scripts/reference.sh
cd "$stage"
export PYTHONPATH="$stage/integration"
for name in before candidate;do
    /usr/bin/python3 -Bu "$root/tests/dd_sidecar_build.py" "$src" "${!name}" "$codecs" "$https" "$stage/$name.elf"
done
/usr/bin/python3 -Bu "$root/tests/dd_sidecars.py" "${options[@]}" "$1" "$stock" "$stage/before.elf" "$stage/candidate.elf"
