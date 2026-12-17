#!/usr/bin/env bash
# L80 with the current committed SQLite provider. No consumer checkout edits.
set -euo pipefail
umask 077
if [[ $# != 4 && $# != 5 ]]; then
    echo 'usage: scripts/dd-ordinary.sh fast|release linux-checkout codecs-checkout https-checkout [pinned-stock-dd]' >&2
    exit 2
fi
case "$1" in fast) export GOOSE_OPT=-O0;; release) export GOOSE_OPT=-O2;; *) exit 2;; esac
export GOOSEW_DAEMON=0
linux=$(realpath "$2")
codecs=$(realpath "$3")
https=$(realpath "$4")
stock=
if [[ $# -ge 5 ]]; then stock=$(realpath "$5"); fi
cd "$(dirname "$0")/.."
root=$PWD
rev=$(git rev-parse HEAD)
# Reproduce the published pair after later SQL compatibility changes.
if [[ ${DD_SHARD_UNIT:-0} != 0 && ${DD_MATCHED_READS:-0} != 0 ]]; then
    echo "Choose a staged unit or a pinned comparison" >&2
    exit 2
fi
case ${DD_MATCHED_READS:-0} in
    0) ;;
    1) rev=61de324ca4b111727ff335e993e2d7828b74c340
       baseline=26f7194c581551af34bb733bb960e7582a379db6 ;;
    tail) rev=7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f
          baseline=61de324ca4b111727ff335e993e2d7828b74c340 ;;
    arena) rev=fb86ea6cc5822205a1b24ab641d0720575287c00
          baseline=61de324ca4b111727ff335e993e2d7828b74c340 ;;
    bootstrap) rev=72a06836c68ebdfa9e72e37510ee2e126e6e0c62
               baseline=7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f
               DD_SHARD_UNIT=1 ;;
    identity) rev=c2ad3d4fc3406059fb9c1bd581ce2a5dc93a582a
              prior=72a06836c68ebdfa9e72e37510ee2e126e6e0c62
              baseline=7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f
              DD_SHARD_UNIT=1 ;;
    open) rev=8d62601d3f75c81b1bba1dbef679a79d9b0ea6ed
          baseline=4c7127135403798895d977941f8895771c30d966 ;;
    words) rev=b93fcd40bdbc5d16be0dd9a2d2162c6e3da7760d
           baseline=4c7127135403798895d977941f8895771c30d966 ;;
    lookup) rev=ac15047c98fdc3693814cd568d420e1efd9f605b
            baseline=49ee0bf243a5e6a03477c6629fd8f677055c97a0 ;;
    catalog) rev=b1a7b822d60dc2595454b65e293a7acd774091c8
            baseline=49ee0bf243a5e6a03477c6629fd8f677055c97a0 ;;
    mapped) rev=a3d5210cbdfe34379e6bf662a6e49d72831fa40e
            baseline=49ee0bf243a5e6a03477c6629fd8f677055c97a0 ;;
    *) echo "DD_MATCHED_READS must be 0, 1, arena, bootstrap, identity, open, words, catalog, mapped, lookup or tail" >&2; exit 2 ;;
esac
git cat-file -e "$rev^{commit}"
host=1d0d203a643abe5cec465d19d623fd67ed24c137
codec=eda743b860182a4c4433940cc51680aa1b00bca0
web=5e8e85621f8328757f691698e4cc4079d33e3c1e
git -C "$linux" cat-file -e "$host^{commit}"
git -C "$codecs" cat-file -e "$codec^{commit}"
git -C "$https" cat-file -e "$web^{commit}"
echo "DD ordinary $GOOSE_OPT sqlite=$rev linux=$host codecs=$codec https=$web"
test "$(node --version)" = v24.22.3
source scripts/reference.sh
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
git -C "$linux" archive "$host" | tar -x -C "$stage"
# Trace DB mapping ranges in the isolated Linux harness. No runner or
# consumer source changes. Only the syscall filter of strace is extended.
grep -Fq '"trace=pread64,read"' "$stage/integration/read_cost.py"
sed -i 's/"trace=pread64,read"/"trace=pread64,read,mmap"/' "$stage/integration/read_cost.py"
grep -Fx "CODECS = \"$codec\"" "$stage/integration/codec_registration.py"
grep -Fx "HTTPS = \"$web\"" "$stage/integration/http_registration.py"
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
if [[ ${DD_COLD_PHASES:-0} == 1 ]]; then /usr/bin/python3 -B tests/dd_cold.py "$stage"; fi
# Run the optional call-site transformation after the pinned worker
# registration. Both match the original open/schema error path.
if [[ ${DD_SHARD_UNIT:-0} == 1 ]]; then
    git show "$rev:scripts/dd_shard_unit.py" >"$stage/integration/dd_shard_unit.py"
    runner="$stage/integration/full_guest.py"
    test "$(grep -Fxc '        live_registered.install_workers(dest,src)' "$runner")" = 1
    sed -i '/^        live_registered\.install_workers(dest,src)$/a\        import dd_shard_unit\n        dd_shard_unit.install(dest)' "$runner"
    echo "TEST ONLY staged DD first-shard unit $rev"
fi
cd "$stage"
PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_live_snapshot.py" "$root" "$rev" "$codecs" "$https" "$stock"
if [[ ${DD_MATCHED_READS:-0} != 0 ]]; then
    test -n "$stock" && test "${DD_COLD_PHASES:-0}" = 0 || exit 2
    git -C "$root" cat-file -e "$baseline^{commit}"
    echo "Comparing SQLite $baseline and $rev, experiment $DD_MATCHED_READS"
    if [[ $DD_MATCHED_READS == identity ]]; then
        git -C "$root" show "$prior:scripts/dd_shard_unit.py" | cmp - "$stage/integration/dd_shard_unit.py"
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_live_snapshot.py" "$root" "$prior" "$codecs" "$https" ""
    fi
    if [[ $DD_MATCHED_READS == bootstrap || $DD_MATCHED_READS == identity ]]; then
        # Restore the pinned host verbatim before staging the ordinary control.
        git -C "$linux" show "$host:integration/full_guest.py" >"$runner"
    fi
    PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_live_snapshot.py" "$root" "$baseline" "$codecs" "$https" ""
    if [[ $DD_MATCHED_READS == identity ]]; then
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_boot_cost.py" "$stock" "$stage/$baseline" "$stage/$prior" "$stage/$rev"
        exit 0
    fi
    if [[ $DD_MATCHED_READS == catalog || $DD_MATCHED_READS == mapped || $DD_MATCHED_READS == lookup || $DD_MATCHED_READS == open || $DD_MATCHED_READS == words ]]; then
        comparison=--open
        if [[ $DD_MATCHED_READS == catalog || $DD_MATCHED_READS == mapped || $DD_MATCHED_READS == lookup ]]; then comparison=--lookup; fi
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_boot_cost.py" "$comparison" "$stock" "$stage/$baseline" "$stage/$rev"
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_short_wal.py" "$stock" "$stage/$baseline" "$stage/$rev"
        if [[ $DD_MATCHED_READS == catalog ]]; then
            PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_short_wal.py" --retained "$stock" "$stage/$baseline" "$stage/$rev"
        fi
        exit 0
    fi
    if [[ $DD_MATCHED_READS == bootstrap ]]; then
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_boot_cost.py" "$stock" "$stage/$baseline" "$stage/$rev"
        exit 0
    fi
    PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_matched.py" "$stock" "$stage/$baseline" "$stage/$rev"
    if [[ $DD_MATCHED_READS != 1 && $GOOSE_OPT == -O2 ]]; then
        PYTHONPATH="$stage/integration" /usr/bin/python3 -uB "$root/tests/dd_list_tasks.py" "$stock" "$stage/$baseline" "$stage/$rev"
    fi
fi
