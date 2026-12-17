# Runtime acceptance

Use the [integrated DD comparison](DD_INTEGRATED.md) for standalone
and native service startup and one-at-a-time KV writes. Keep DD's
manifest primary. Qualify an alternate provider in both profiles
before presenting its timings. Compare identical transactions,
acknowledgments, sync settings, row versions and reopened files.
Score wall time against native and the manifest using the
[two-block rule](#decision-rule). Keep CPU diagnostics separate.
The older `ca6dff2` matrix below is historical. Its stock DD cold
results expire at the change to transactional shard initialization.
No integrated list, point or snapshot win is inferred.

## Historical targets

The long-term goal is to beat both references on the operations they
actually provide. No aggregate score can hide a losing case. The
[revision decoding experiment](RUNTIME_RESULTS.md) stayed outside
ordinary builds. The [writer follow-up](WRITE_RUNTIME.md)
measures durable KV acknowledgment and shared lookup costs. The next
write target is the cost of validating a growing committed WAL under
independent statement visibility.

The [sidecar experiment](SIDECARS.md) did not repeat. Reordering syncs
or retaining a snapshot between independent SQL statements would
change the contract. Neither is an eligible optimization.

## Isolated write follow-up

Run [the storage comparison](WRITE_RUNTIME.md#reproduction) to compare
the `10ff0cb` worker and the checked lookup transfers at `89e67aa`.
Keep a single commit after TRUNCATE separate from a sequence of
single commits, a retained stock snapshot starting at 33 frames and
an eight-key batch. Keep reply timing, syscall traces and phase probes
in distinct runs. Require the same two-block rule on both repeats,
stock integrity and exact versioned rows. The replacement and
end-to-end gates remain independent.

## References and starting point

Use Linux x86-64. Compare unmodified private main
`21bf9ab7b35576c990462f8b0d32d1aee63c95c5` against a separately
built candidate and the appropriate stock implementation. Measure
fast and release separately using direct goosew v2026.6-2 to
wtime-aot v0.14.0 x64. [build.sh](build.sh) pins both digests.
Only the independent oracles use SQLite C.

* End to end, use [stock native DD](SPEC.md#stock-dd-loopback-restart)
  SHA-256 `38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179`.
  Use DD `ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae`, ordinary Linux
  `1d0d203a643abe5cec465d19d623fd67ed24c137`, codecs
  `eda743b860182a4c4433940cc51680aa1b00bca0` and HTTPS
  `5e8e85621f8328757f691698e4cc4079d33e3c1e`. No scoped list switch.
* For isolated writes and checkpointing use [pinned stock SQLite
  3.46.1](scripts/reference.sh) through a persistent independent
  process. Match the line protocol, transaction, journal mode, FULL
  synchronization, foreign keys and output on disposable copies.
  Include the driver in each time. Compare only within that protocol.

| Surface | Workload | Required check |
|---|---|---|
| Native DD HTTP | Ten KV results after k090000 in 100,000 routed keys on 32 shards, separately at 0, 1 and 33 WAL frames | Exact ordered values, floor 34, old reader where pinned, integrity |
| Native DD HTTP | Scriptw point at one frame and default JS snapshot at 33 frames, 1,000 Memory fields each | Alternate k1000 and k0999, exact bytes, old reader and integrity |
| Isolated DD storage | One bound worker KV upsert with floor reservation, followed by a separately timed TRUNCATE checkpoint | Same typed row and floor, zero WAL length after checkpoint, full stock reopen and integrity |

The [previous fresh release sample](SIDECARS.md) was 58.77 ms
stock against 76.59 ms Goose at cold p50. Warm p50 was 9.03 and
4.49 ms. These are orientation values only. Remeasure all arms
together. Keep the [540 KB projection gap](SHARD_STARTUP.md)
outside performance comparisons until both sides return the same result.

## Decision rule

Use identical stock seeds and settings. Take all six provider orders
twice per block, then repeat in reverse order. Report first HTTP
response after health only, with the OS cache available, separately
from 31 warm requests per process. Keep the common intervening
request from L80. Report group CPU and memory on separate diagnostic
starts. Time persistent writes and checkpoints separately after
opening all three connections. Report medians and nearest-rank p95.
Keep all valid observations, including tails.

Require at least 5% lower median than the reference in **each** of
the two blocks and no increase in pooled p95 for a win on that
metric. Apply the same test against the starting build. A split,
missing or inconclusive result earns no win. Do not promote a cold
optimization without repeatable improvement on its target and
verification that warm list, point, snapshot, short WAL and write
controls are preserved. A winning cell cannot establish replacement.

Require both `scripts/check.sh` profiles, the [ordinary composed
gate](SPEC.md#ordinary-native-dd-gate) and all 62 pinned SQL shapes.
Failures, skipped coverage or any change to results, visibility,
durability or resource guarantees block promotion. The [replacement
gate](READINESS.md) additionally requires operational coverage and
physical durability evidence outside these local tests.

## Replay the revision experiment

Use the same [ordinary prerequisites](SPEC.md#ordinary-native-dd-gate)
and a full clone containing the starting commit. Supply absolute paths
to the three provider checkouts and to the independently built native
DD server. [The runner](scripts/runtime-target.sh) verifies the pins,
applies the [experimental diff](benchmarks/dd-reads/runtime-revision.patch)
to a disposable Git index and checks the resulting tree. It extracts
both builds, runs the clean direct workflows and the ordinary staged
DD gate, then checks hashes before timing. Preload the usual pinned
toolchain archives for an offline run. Keep benchmark execution serial.

```bash
set -euo pipefail
for profile in release fast; do
    ./scripts/runtime-target.sh "$profile" "$linux" "$codecs" "$https" "$stock_dd" > "$profile.log" 2>&1
    grep -E '^(RUNTIME |storage |wall |diagnostic |PASS (release|fast)$)' "$profile.log" > "$profile.dat"
done
./scripts/runtime-target.sh phases "$linux" "$codecs" "$https" "$stock_dd" > phases.log 2>&1
grep '^PHASE ' phases.log > phases.dat
/usr/bin/python3 -B tests/runtime_phases.py phases.dat
/usr/bin/python3 -B tests/runtime_report.py release.dat fast.dat
```

A complete observation log ends in `PASS` and its profile. This attests
the response, data and integrity checks. [The scorer](tests/runtime_report.py)
verifies both profiles, digest headers, order, dimensions and completion.
It exits 2 when the stock runtime target remains open. A malformed
recording fails separately. Freeze new pairs of digests after testing
new builds. Never substitute a different input or omit a losing cell.

**HTTP.** Each cell uses 24 fresh starts, two blocks of 12, 744 warm
samples and six additional diagnostic starts. Recreate the stock seed
per workload and profile. Close stock after TRUNCATE for zero frames.
Otherwise keep stock readers on the first revision with one or 33
committed frames, reaching floor 34. The L80 request driver compares
every returned value with the expected fixture. Existing files and
retained frames may be in the OS cache. This measures the first real
request after health, excluding deployment and process launch.

**Storage.** Start one checked connection per provider and read the
floor on each. Send identical line commands to the persistent DD
memory64 SQL owners and a Python worker using the pinned stock library.
Seed 5,201 stock rows including a mutable key. Alternate a one-row
`BEGIN IMMEDIATE` reservation and upsert with TRUNCATE for 24 cycles.
Read the floor inside the transaction and after commit, verify the
typed row and floor from another stock connection, verify empty WALs
after each checkpoint and compare every rowid and value after close
and stock reopen. Time each command through receipt of its reply.
The stock worker uses the same SQL directly. The Python and Goose
drivers have different overhead. Process memory includes the driver.
No storage result describes end-to-end HTTP write latency.

**Units.** The data header lists SHA-256 for stock DD, before and
candidate DD, before and candidate SQL owners, then schema. Each row
gives phase, workload, frame setting, trial and arm. For storage the
fields are elapsed ns, worker CPU ns, worker VmHWM KiB and WAL bytes.
Wall rows have 32 HTTP times in ns. Diagnostic rows begin with aggregate
PSS KiB after first response and server leader VmHWM KiB after the
warm calls. Each subsequent triple gives elapsed ns, CPU ns and number
of processes. Linux process CPU clocks include thread work. A newly
observed process contributes CPU since birth. Reject loss of an
observed process during a request. Short-lived children that exist
entirely between observations would be missed. Leader high water
excludes other processes, so compare group PSS separately.

**Phase probe.** Only disposable release builds have timers. Compare
12 alternating paired cold storage calls per WAL length, validating
the 32-shard list result, 170 SQL queries and 426 independent window
scans on each. Report component medians separately from HTTP data.
The measured walk excludes page acquisition but can include faults
while touching mapped bytes. This probe cannot attribute a particular
HTTP tail to a specific phase.
