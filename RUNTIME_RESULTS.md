# Runtime matrix at 21bf9ab

Historical DD `ca6dff2` fixture. See [the integrated DD baseline](DD_INTEGRATED.md) for current startup and single-write measurements.

See the [later isolated write comparison](WRITE_RUNTIME.md) for the
ordinary writer change. The HTTP and rejected decoder results below
belong to the original pins.

**Keep the shipped decoder.** The [experimental short-cell decoder](benchmarks/dd-reads/runtime-revision.patch)
passed conformance, but it did not produce a repeatable cold-list win.
In release, the before and trial medians with no retained WAL were
72.01 and 72.07 ms in the first block and 69.28 and 67.82 ms in the
second. Pooled p95 improved from 90.52 to 78.67 ms. First CPU p50
rose from 51.50 to 53.40 ms in the separate diagnostic processes.
With one retained frame even the pooled cold median rose slightly.

Against native DD, the shipped release build won all three warm
list cells and both Scriptw point cells. Stock won all three cold
lists and both default JS snapshot cells. Against the separate
SQLite worker, stock won both the write and TRUNCATE. Each Goose
write left three 4,120-byte frames after the WAL header, versus two
on stock. Neither cumulative throughput nor a production speedup
can be inferred from this single-row workload.

Fast produced the same winners. The trial raised its cold median
at all three WAL lengths. At 33 frames fast p95 increased from
87.05 to 101.41 ms. No trial-versus-main timing cleared the
threshold in either direction across the 24 profile and workload
combinations. Inconclusive cells earn no performance credit.

Main denotes the ordinary provider at `21bf9ab`. Trial denotes
tree `dc51b62553863c340a7e36c4815b0ee21db770ae`. The [matrix and
commands](RUNTIME.md) specify inputs and acceptance. No target
uses the staged read-unit switch. No statements share revision
evidence. No sync, lock, checksum or checkpoint was removed.

## Elapsed time

All times are p50 / p95 in milliseconds. The three right columns show
the winner under the [decision rule](RUNTIME.md#decision-rule). An open
cell means neither provider cleared both requirements. Stock refers to
native DD on HTTP and the independent SQLite worker on storage calls.

| Build | Case | Frames | Timing | Stock | Main | Trial | Main vs stock | Trial vs stock | Trial vs main |
|---|---|---:|---|---:|---:|---:|---|---|---|
| release | KV list | 0 | first | 50.655/76.893 | 71.604/90.522 | 69.207/78.674 | stock | stock | open |
| release | KV list | 0 | warm | 8.861/10.309 | 4.390/5.908 | 4.380/5.400 | main | trial | open |
| release | KV list | 1 | first | 36.598/47.465 | 48.623/61.948 | 48.848/59.181 | stock | stock | open |
| release | KV list | 1 | warm | 8.820/10.450 | 4.974/6.005 | 5.043/6.112 | main | trial | open |
| release | KV list | 33 | first | 36.005/58.293 | 65.768/86.103 | 65.130/78.015 | stock | stock | open |
| release | KV list | 33 | warm | 8.836/10.603 | 6.892/8.592 | 6.949/8.570 | main | trial | open |
| release | Scriptw point | 1 | first | 263.757/333.672 | 31.255/37.913 | 30.815/33.918 | main | trial | open |
| release | Scriptw point | 1 | warm | 6.967/9.538 | 0.997/1.378 | 0.998/1.217 | main | trial | open |
| release | JS snapshot | 33 | first | 5.880/6.988 | 23.519/27.003 | 23.988/26.314 | stock | stock | open |
| release | JS snapshot | 33 | warm | 3.958/5.319 | 9.953/13.489 | 10.201/14.157 | stock | stock | open |
| release | KV write | – | isolated | 0.703/1.240 | 3.645/4.524 | 3.614/3.957 | stock | stock | open |
| release | TRUNCATE | – | isolated | 0.560/0.694 | 1.617/2.144 | 1.592/2.012 | stock | stock | open |
| fast | KV list | 0 | first | 52.838/66.153 | 77.845/103.284 | 80.100/110.022 | stock | stock | open |
| fast | KV list | 0 | warm | 8.813/11.406 | 4.736/5.547 | 4.758/5.690 | main | trial | open |
| fast | KV list | 1 | first | 37.269/52.013 | 54.267/59.725 | 55.305/58.555 | stock | stock | open |
| fast | KV list | 1 | warm | 8.833/12.364 | 5.398/6.461 | 5.352/6.701 | main | trial | open |
| fast | KV list | 33 | first | 35.945/46.702 | 72.022/87.051 | 74.291/101.413 | stock | stock | open |
| fast | KV list | 33 | warm | 8.713/10.359 | 7.369/8.803 | 7.404/8.797 | main | trial | open |
| fast | Scriptw point | 1 | first | 275.150/328.285 | 31.958/35.276 | 31.939/45.451 | main | trial | open |
| fast | Scriptw point | 1 | warm | 7.002/9.015 | 1.025/1.260 | 1.000/1.260 | main | trial | open |
| fast | JS snapshot | 33 | first | 5.939/6.443 | 26.509/39.404 | 25.758/29.738 | stock | stock | open |
| fast | JS snapshot | 33 | warm | 3.953/4.956 | 11.882/16.860 | 11.772/16.901 | stock | stock | open |
| fast | KV write | – | isolated | 0.753/1.062 | 4.384/5.087 | 4.312/4.544 | stock | stock | open |
| fast | TRUNCATE | – | isolated | 0.629/0.907 | 1.851/2.295 | 1.784/2.314 | stock | stock | open |

## CPU and memory

Process CPU p50 / p95 in ms. For HTTP these are six additional starts
and 186 warm calls per cell. Cold CPU p95 is the maximum of six. For
storage the same 24 observations supply both elapsed time and CPU.

| Build | Case | Frames | Timing | Stock | Main | Trial |
|---|---|---:|---|---:|---:|---:|
| release | KV list | 0 | first | 37.991/44.090 | 51.496/54.885 | 53.397/55.402 |
| release | KV list | 0 | warm | 8.888/10.843 | 4.472/5.702 | 4.434/5.672 |
| release | KV list | 1 | first | 37.299/38.752 | 46.758/50.207 | 48.730/98.869 |
| release | KV list | 1 | warm | 9.070/11.343 | 5.165/6.787 | 5.043/6.890 |
| release | KV list | 33 | first | 37.495/54.061 | 64.117/158.229 | 63.111/65.285 |
| release | KV list | 33 | warm | 8.810/9.940 | 7.296/8.990 | 7.289/9.265 |
| release | Scriptw point | 1 | first | 269.096/385.882 | 31.933/33.170 | 29.160/32.003 |
| release | Scriptw point | 1 | warm | 7.028/15.921 | 0.915/1.213 | 0.870/1.134 |
| release | JS snapshot | 33 | first | 6.140/6.412 | 23.138/24.130 | 23.959/25.242 |
| release | JS snapshot | 33 | warm | 3.670/5.608 | 10.345/14.425 | 10.098/13.229 |
| release | KV write | – | isolated | 0.197/0.280 | 3.040/3.429 | 3.120/3.430 |
| release | TRUNCATE | – | isolated | 0.143/0.201 | 0.920/1.062 | 0.966/1.121 |
| fast | KV list | 0 | first | 42.423/53.481 | 62.706/64.729 | 61.925/65.785 |
| fast | KV list | 0 | warm | 8.728/9.798 | 4.632/5.604 | 4.548/5.418 |
| fast | KV list | 1 | first | 37.038/42.803 | 51.186/56.937 | 50.982/56.242 |
| fast | KV list | 1 | warm | 8.695/13.704 | 5.266/6.682 | 5.282/8.165 |
| fast | KV list | 33 | first | 34.530/46.470 | 67.679/71.208 | 68.821/77.763 |
| fast | KV list | 33 | warm | 8.541/11.283 | 7.175/8.235 | 7.435/10.570 |
| fast | Scriptw point | 1 | first | 271.270/337.756 | 31.879/50.742 | 27.593/31.303 |
| fast | Scriptw point | 1 | warm | 6.648/7.365 | 0.837/0.965 | 0.834/0.963 |
| fast | JS snapshot | 33 | first | 5.639/6.286 | 25.204/26.090 | 25.441/26.795 |
| fast | JS snapshot | 33 | warm | 3.505/4.987 | 11.776/19.293 | 11.469/15.451 |
| fast | KV write | – | isolated | 0.231/0.292 | 3.751/4.232 | 3.635/3.998 |
| fast | TRUNCATE | – | isolated | 0.160/0.238 | 1.051/1.291 | 0.996/1.065 |

First-response group PSS medians and maximum observed leader high
water in MiB. Each stock worker measurement includes the Python
interpreter. The memory columns cover different process sets. Leader
high water cannot estimate total service peak memory.

| Build | Case | Frames | Stock PSS | Main PSS | Trial PSS | Stock peak | Main peak | Trial peak |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| release | KV list | 0 | 40.86 | 28.70 | 28.57 | 43.55 | 17.33 | 17.38 |
| release | KV list | 1 | 40.49 | 28.13 | 27.97 | 43.70 | 17.31 | 17.37 |
| release | KV list | 33 | 40.40 | 28.11 | 27.98 | 43.63 | 17.35 | 17.40 |
| release | Scriptw point | 1 | 145.42 | 142.27 | 142.19 | 148.87 | 127.37 | 127.36 |
| release | JS snapshot | 33 | 18.15 | 28.44 | 28.26 | 35.74 | 18.89 | 18.93 |
| release | storage worker | – | – | – | – | 24.23 | 5.77 | 7.32 |
| fast | KV list | 0 | 40.87 | 29.12 | 27.17 | 43.55 | 18.46 | 16.59 |
| fast | KV list | 1 | 40.38 | 28.56 | 26.62 | 43.57 | 18.45 | 16.58 |
| fast | KV list | 33 | 40.42 | 28.52 | 26.62 | 43.63 | 18.49 | 16.58 |
| fast | Scriptw point | 1 | 145.50 | 119.81 | 117.09 | 148.98 | 105.23 | 102.38 |
| fast | JS snapshot | 33 | 18.13 | 28.93 | 27.00 | 35.75 | 20.11 | 18.23 |
| fast | storage worker | – | – | – | – | 24.24 | 5.28 | 5.53 |

## What still costs time

The [separate release probe](benchmarks/dd-reads/21bf9ab-runtime-phases.dat)
used 12 pairs per WAL length. Each time is a median in milliseconds
for the first storage call across all 32 shards. Sync and creation
are nested inside preparation and attachment. Open-stage checks
are excluded from statement counters. The WAL prefix column includes
window setup even with zero frames. Transfer is MAX page acquisition.
The remaining MAX walk includes traversal and record validation.

| Frames | Build | Total | Prepare | Attach | Sync | Create | WAL prefix | Transfer | MAX walk |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 0 | Main | 75.067 | 25.316 | 12.654 | 17.801 | 4.748 | 3.188 | 3.805 | 12.773 |
| 0 | Trial | 78.483 | 26.673 | 12.748 | 18.669 | 4.920 | 3.234 | 3.878 | 13.563 |
| 1 | Main | 49.580 | 4.083 | 2.277 | 3.084 | 0 | 9.381 | 3.890 | 13.150 |
| 1 | Trial | 50.070 | 4.085 | 2.250 | 3.116 | 0 | 9.189 | 3.747 | 13.547 |
| 33 | Main | 68.068 | 4.354 | 2.164 | 3.293 | 0 | 23.076 | 3.771 | 12.830 |
| 33 | Trial | 67.520 | 4.604 | 2.192 | 3.405 | 0 | 23.284 | 3.610 | 13.397 |

The targeted walk became slower at every frame count. Even the
entire zero-frame walk is smaller than the observed cold HTTP
median gap. The measurements come from separate runs and cannot
be subtracted to predict a new HTTP latency.

For fresh databases, all 96 syncs and 64 creates remained. With 33
frames the 426 independent validation windows account for 55,836,672
mapped WAL bytes and 2,226,992 WAL pread bytes on the first HTTP list.
These are logical ranges. Neither figure measures physical disk I/O.
Sharing a validated prefix after dropping a reader mark would make
external commits or a recycled WAL unsafe to interpret.

The next storage experiment should separate page-one publication
from the unavoidable KV and floor updates. The current
[window publisher](sqlite/window_edit.goose) stages page one for
the generation stamp on every write. Before changing that contract,
prove equivalent generation visibility, restart and extent validation
under mixed stock writers and pinned readers. An HTTP list improvement
still needs a separate way to reduce startup costs without combining
independently visible statements.

## Verification and limits

These are local runs. The [gate extracts](benchmarks/dd-reads/21bf9ab-runtime-checks.txt)
record 36 suites per profile, 414 tests on the starting code and 415
on the candidate. Both report 62 recognized statements at 77 sites.
The candidate ran fresh `scripts/check.sh` and ordinary staged DD
checks in both profiles. The comparison reused starting SQL owners
and their conformance logs from `b1a7b82`. The engine, DD guest
sources, vendored dependencies and link logic are unchanged at
`21bf9ab`. Rebuilt before servers matched those logged digests
exactly. The stock DD reference was an independently built, pinned
executable. The SQLite oracle used the pinned Debian library.

Stock reopen, logical integrity, lock contention, process interruption,
WAL recovery, checkpoint, restart and mixed-writer visibility passed
for the documented subset. The staged server bound all 22 imports.
The standalone direct backend still lacks the unbound DD SQL host
and the whole-file control reports a separate range-read import gap.
A larger 540,000-byte Memory projection returned 500 on both Goose
servers and 200 on stock. This unsupported case earns no timing win.
Physical power loss, general recovery and production supervision
remain open. The DD replacement command still exits 2. Hosted Actions
were billing-blocked.

[Release rows](benchmarks/dd-reads/21bf9ab-runtime-release.dat) and
[fast rows](benchmarks/dd-reads/21bf9ab-runtime-fast.dat) contain
the unrounded samples. Replay the complete comparison from the root.
The last command intentionally exits 2 for these results.

```bash
/usr/bin/python3 -B tests/runtime_phases.py benchmarks/dd-reads/21bf9ab-runtime-phases.dat
/usr/bin/python3 -B tests/runtime_report.py benchmarks/dd-reads/21bf9ab-runtime-{release,fast}.dat
```
