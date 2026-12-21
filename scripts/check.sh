#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset GOOSEW WTIME_AOT
if grep -q '\[always\]' /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null; then
    /usr/bin/python3 -c 'import ctypes, sys; sys.exit(0 if ctypes.CDLL(None).prctl(42, 0, 0, 0, 0) == 1 else 1)' || {
        echo 'error: transparent_hugepage/enabled is [always]; qualification requires madvise/never (Debian 13 default) or PR_SET_THP_DISABLE=1' >&2
        exit 2
    }
fi
case "${1:-release}" in
    fast) opt=-O0; flags=(-O0 --debug) ;;
    release) opt=-O2; flags=(-O2) ;;
    replacement) exec /usr/bin/python3 -B tests/gate.py replacement ;;
    *) echo 'usage: scripts/check.sh [fast|release|replacement]' >&2; exit 2 ;;
esac
./build.sh "${flags[@]}"
source scripts/reference.sh
timeout 90 /usr/bin/python3 -B tests/pager_probe.py
timeout 90 /usr/bin/python3 -B tests/gate.py offline
echo "PASS · Gate A offline images"
./scripts/faults.sh "${flags[@]}"
timeout 90 /usr/bin/python3 -B tests/gate.py transaction
./scripts/linux.sh "$opt"
timeout 90 /usr/bin/python3 -B tests/gate.py linux
echo "REFERENCE ONLY · POSIX lock oracle vs separate SQLite processes"
timeout 30 /usr/bin/python3 -B tests/gate.py kernel-oracle
./scripts/dd.sh "$opt" "${1:-release}"
timeout 60 /usr/bin/python3 -B tests/gate.py wal-reader
timeout 60 /usr/bin/python3 -B tests/gate.py wal-append
timeout 90 /usr/bin/python3 -B tests/gate.py wal-write
timeout 90 /usr/bin/python3 -B tests/gate.py wal-recover
timeout 90 /usr/bin/python3 -B tests/gate.py wal-checkpoint
timeout 90 /usr/bin/python3 -B tests/gate.py wal-passive
timeout 90 /usr/bin/python3 -B tests/gate.py wal-reset
timeout 90 /usr/bin/python3 -B tests/gate.py wal-generation
timeout 120 /usr/bin/python3 -B tests/gate.py wal-regions
timeout 120 /usr/bin/python3 -B tests/gate.py wal-growth
echo 'PARTIAL · DD rollback KV, Memory, cache and memory64 owner reads, KV writes, cache statements and observer invalidation tested. Gate B replacement remains BLOCKED'
/usr/bin/python3 -B tests/metrics.py "${1:-release}"
