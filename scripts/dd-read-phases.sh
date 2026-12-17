#!/usr/bin/env bash
# Only temporary source copies receive clock probes. Run after scripts/check.sh release.
set -euo pipefail
umask 077
if [[ $# != 2 ]]; then echo 'usage: scripts/dd-read-phases.sh linux-checkout pinned-stock-dd' >&2; exit 2; fi
linux=$(realpath "$1")
stock=$(realpath "$2")
cd "$(dirname "$0")/.."
source scripts/reference.sh
export GOOSEW_DAEMON=0
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
dd=abc1b96ae7ce0fb84e089784c224b0df8a245bd7c0c85ed899104c989a560f67
echo "$dd  toolchain/$dd" |sha256sum --check
tar -xzf "toolchain/$dd" --strip-components=1 -C "$stage" "dd-ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src"
git -C "$linux" archive 1d0d203a643abe5cec465d19d623fd67ed24c137 |tar -x -C "$stage"
before=26f7194c581551af34bb733bb960e7582a379db6
after=61de324ca4b111727ff335e993e2d7828b74c340
probe=tests/dd_read_phases.py
case ${DD_LIST_PHASES:-0} in
    0) ;;
    1|controls) before=$after; after=7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f ;;
    arena|arena-controls) before=$after; after=fb86ea6cc5822205a1b24ab641d0720575287c00 ;;
    bootstrap) before=7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f
               after=72a06836c68ebdfa9e72e37510ee2e126e6e0c62
               probe=tests/dd_list_phases.py ;;
    identity) before=72a06836c68ebdfa9e72e37510ee2e126e6e0c62
              after=c2ad3d4fc3406059fb9c1bd581ce2a5dc93a582a
              probe=tests/dd_list_phases.py ;;
    open) before=4c7127135403798895d977941f8895771c30d966
          after=8d62601d3f75c81b1bba1dbef679a79d9b0ea6ed
          probe=tests/dd_list_phases.py ;;
    words) before=4c7127135403798895d977941f8895771c30d966
           after=b93fcd40bdbc5d16be0dd9a2d2162c6e3da7760d
           probe=tests/dd_list_phases.py ;;
    lookup) before=49ee0bf243a5e6a03477c6629fd8f677055c97a0
            after=ac15047c98fdc3693814cd568d420e1efd9f605b
            probe=tests/dd_lookup.py ;;
    catalog) before=49ee0bf243a5e6a03477c6629fd8f677055c97a0
             after=b1a7b822d60dc2595454b65e293a7acd774091c8
             probe=tests/dd_open_stages.py
             export DD_LIST_PHASES=open ;;
    startup) before=49ee0bf243a5e6a03477c6629fd8f677055c97a0
             after=ea83a6cbcd981dae13b9a8e9b7b7807718e00fb5
             probe=tests/dd_open_stages.py
             export DD_LIST_PHASES=open ;;
    mapped) before=49ee0bf243a5e6a03477c6629fd8f677055c97a0
            after=a3d5210cbdfe34379e6bf662a6e49d72831fa40e
            probe=tests/dd_lookup.py
            export DD_LIST_PHASES=lookup ;;
    *) echo 'DD_LIST_PHASES must be 0, 1, controls, bootstrap, identity, open, words, catalog, startup, mapped, lookup, arena or arena-controls' >&2; exit 2 ;;
esac
if [[ ${DD_LIST_PHASES:-0} == 1 || ${DD_LIST_PHASES:-0} == arena ]]; then
    probe=tests/dd_list_phases.py
fi
for rev in "$before" "$after"; do
    root="$stage/$rev"
    mkdir -p "$root/out" "$root/toolchain/linux"
    git archive "$rev" |tar -x -C "$root"
    cp toolchain/linux/*.tar.gz "$root/toolchain/linux/"
    PYTHONPATH="$root/scripts:$PWD/tests" /usr/bin/python3 -BP "$probe" build "$stage/src" "$stage/$rev.elf"
done
PYTHONPATH="$stage/integration:$PWD/tests" /usr/bin/python3 -BP "$probe" measure "$stock" "$stage/$before.elf" "$stage/$after.elf"
