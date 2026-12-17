#!/usr/bin/env bash
# Rebuild both providers on disposable trees. Run profiles serially.
set -euo pipefail
umask 077
if [[ $# != 5 ]]; then
    echo 'usage: scripts/runtime-target.sh fast|release|phases linux codecs https stock-dd' >&2
    exit 2
fi
case "$1" in
    release|phases) export GOOSE_OPT=-O2 ;;
    fast) export GOOSE_OPT=-O0 ;;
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
before=21bf9ab7b35576c990462f8b0d32d1aee63c95c5
host=1d0d203a643abe5cec465d19d623fd67ed24c137
codec=eda743b860182a4c4433940cc51680aa1b00bca0
web=5e8e85621f8328757f691698e4cc4079d33e3c1e
test "$(node --version)" = v24.22.3
echo "38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179  $stock" |sha256sum --check
git -C "$codecs" cat-file -e "$codec^{commit}"
git -C "$https" cat-file -e "$web^{commit}"
git -C "$linux" archive "$host" |tar -xC "$stage"
grep -Fx "CODECS = \"$codec\"" "$stage/integration/codec_registration.py"
grep -Fx "HTTPS = \"$web\"" "$stage/integration/http_registration.py"

# The experiment is never applied to a working checkout. Verify the
# resulting source tree independently of git's author and timestamp.
src=$stage/provider
git clone -q --no-hardlinks --no-checkout "$root" "$src"
git -C "$src" read-tree "$before"
git -C "$src" apply --cached --unidiff-zero "$root/benchmarks/dd-reads/runtime-revision.patch"
candidate=$(git -C "$src" write-tree)
test "$candidate" = dc51b62553863c340a7e36c4815b0ee21db770ae

source scripts/reference.sh
dd=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin https://codeload.github.com/mewhhaha/dd/tar.gz/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae "$dd"
mkdir -p "$stage/build"
cp "toolchain/$dd" "$stage/build/dd.tar.gz"
if [[ $1 == phases ]]; then
    export DD_LIST_PHASES=open
    tar -xzf "toolchain/$dd" --strip-components=1 -C "$stage" dd-ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src
else
    # Same syscall filter as the ordinary gate. Never enabled in timed runs.
    grep -Fq '"trace=pread64,read"' "$stage/integration/read_cost.py"
    sed -i 's/"trace=pread64,read"/"trace=pread64,read,mmap"/' "$stage/integration/read_cost.py"
fi
for arm in before candidate; do
    folder=$stage/$arm
    mkdir -p "$folder/out" "$folder/toolchain/linux"
    git -C "$src" archive "${!arm}" |tar -xC "$folder"
    for f in toolchain/linux/*.tar.gz; do
        if [[ -f $f ]]; then cp "$f" "$folder/toolchain/linux/"; fi
    done
    if [[ $1 == phases ]]; then
        PYTHONPATH="$folder/scripts:$root/tests" /usr/bin/python3 -BP tests/dd_open_stages.py build "$stage/src" "$stage/$arm.elf"
        continue
    fi
    for f in toolchain/*; do
        if [[ -f $f ]]; then cp "$f" "$folder/toolchain/"; fi
    done
    "$folder/scripts/check.sh" "$1"
    cp "$folder"/toolchain/linux/*.tar.gz "$stage/build/"
    for h in 836c4efae609a4bff5a58fbf4290801073ee5f4162d8fee6ea07c93d68f19892 f87b98eaee971505eb8068b0c09de28feec996050d3394bff3360b1635346512; do
        if [[ -f "$folder/toolchain/$h" ]];then cp "$folder/toolchain/$h" "$stage/build/$h.tar.gz";fi
    done
    (cd "$stage" && PYTHONPATH="$stage/integration" /usr/bin/python3 -Bu "$root/tests/dd_live_snapshot.py" "$src" "${!arm}" "$codecs" "$https" "$stock")
done
export PYTHONPATH="$stage/integration"
if [[ $1 == phases ]]; then
    /usr/bin/python3 -Bu tests/runtime_phases.py "$stock" "$stage/before.elf" "$stage/candidate.elf"
else
    cmp "$stage/before/out/dd-state_shard.sql" "$stage/candidate/out/dd-state_shard.sql"
    /usr/bin/python3 -Bu tests/runtime_target.py "$1" "$stock" "$stage/$before" "$stage/$candidate" \
        "$stage/before/out/dd-sql" "$stage/candidate/out/dd-sql" "$stage/candidate/out/dd-state_shard.sql"
fi
