#!/usr/bin/env bash
# Rebuild both storage arms from scratch. stdout contains only scored rows.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
case "${1:-}" in
    fast|release) profile=$1 ;;
    *) echo "usage: $0 fast|release" >&2; exit 2 ;;
esac
export GOOSEW_DAEMON=0
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
before=10ff0cb83368f10fc5d9d9c8375d8898ecc96726
source scripts/reference.sh >&2
dd=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
pin https://codeload.github.com/mewhhaha/dd/tar.gz/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae "$dd"
for arm in before candidate; do
    dir=$stage/$arm
    mkdir -p "$dir/out" "$dir/toolchain/linux"
    if [[ $arm == before ]]; then
        git archive "$before" |tar -xC "$dir"
    else
        cp -R sqlite sqlite.goose scripts vendor tests "$dir/"
    fi
    cp tests/write_probe.py tests/dd_writer_phases.py "$dir/tests/"
    cp "toolchain/$dd" "$dir/toolchain/"
    for archive in toolchain/linux/*.tar.gz; do
        if [[ -f $archive ]]; then cp "$archive" "$dir/toolchain/linux/"; fi
    done
    (cd "$dir"; /usr/bin/python3 -B tests/write_probe.py "$profile" "$dir") >&2
done
cmp "$stage/before/out/dd-state_shard.sql" "$stage/candidate/out/dd-state_shard.sql"
/usr/bin/python3 -B tests/write_runtime.py "$profile" "$stage" "$stage/candidate/out/dd-state_shard.sql"
