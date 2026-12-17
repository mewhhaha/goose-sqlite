# Runtime acceptance

The long-term goal is to beat both references on the operations they
actually provide. No aggregate score can hide a losing case. The next
checkpoint targets revision decoding during the first KV list.
The [sidecar experiment](SIDECARS.md) did not repeat. Reordering syncs
or retaining a snapshot between independent SQL statements would
change the contract. Neither is an eligible optimization.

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
