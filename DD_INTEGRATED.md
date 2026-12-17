# Integrated DD startup and KV writes

**Native DD still leads on the first write.** At [DD 2ee9304](https://github.com/mewhhaha/dd/commit/2ee9304f0a3d877faef578594060a46b8b577e1a),
launch through the first KV reply took 383 ms at the native release
median and 632 ms on standalone DD with its checked-in providers.
Readiness alone took 371 and 607 ms. Timing just the request after
readiness gave 11.66 and 24.16 ms. A single write cannot explain
the launch gap.

The primary comparison uses DD's [manifest](https://github.com/mewhhaha/dd/blob/2ee9304f0a3d877faef578594060a46b8b577e1a/experiments/standalone/providers.json)
with SQLite `0ab9799`. A separate build with only SQLite changed to
`cc7f68f` improved later release writes from 3.33 to 2.20 ms.
Native took 0.71 ms. The alternate reduced the first release
request median but raised its p95 from 26.80 to 27.81 ms, so that
comparison remains open. On reopening control and cache alone,
the manifest beat the alternate at release readiness. No default changed. [Reproduction and raw
samples](benchmarks/dd-2ee9304/README.md) include the exact pins.

## Wall latency

Each cell gives p50/p95 ms across 24 starts or 192 later requests.
The last two columns score manifest vs native and alternate vs manifest
with the [two-block rule](RUNTIME.md#decision-rule). Open earns no win.
Launch → reply includes the readiness check and the full first public
response. Ready ends at a successful private `/readyz`. First PUT
starts after readiness on a new HTTP connection. Later PUTs use the
same client with one request outstanding. PUT refers to one awaited
KV operation in a Scriptw HTTP POST. No batching or warm-up writes.

| Build | Storage | Interval | Native | Manifest | Current | Primary win | Provider win |
|---|---|---|---:|---:|---:|---|---|
| release | Empty | Ready | 12.31/15.22 | 12.84/17.25 | 12.31/22.56 | open | open |
| release | Empty | Launch → reply | 12.71/15.44 | 13.22/17.53 | 12.53/22.80 | open | open |
| release | Existing | Ready | 6.97/8.39 | 8.39/12.88 | 9.59/16.64 | native | manifest |
| release | Existing | Launch → reply | 7.18/8.58 | 8.73/13.05 | 9.78/17.09 | native | open |
| release | New shard | Ready | 371.44/432.55 | 607.22/667.78 | 583.86/655.89 | native | open |
| release | New shard | Launch → reply | 382.75/469.52 | 632.03/692.10 | 607.33/679.03 | native | open |
| release | New shard | First PUT | 11.66/14.84 | 24.16/26.80 | 22.55/27.81 | native | open |
| release | New shard | Later PUT | 0.71/1.71 | 3.33/3.97 | 2.20/2.85 | native | current |
| release | Reopen | Ready | 39.52/44.58 | 161.93/197.07 | 161.86/168.20 | native | open |
| release | Reopen | Launch → reply | 49.85/66.02 | 184.45/219.58 | 182.08/187.42 | native | open |
| release | Reopen | First PUT | 9.94/17.59 | 21.58/24.28 | 18.71/24.97 | native | open |
| release | Reopen | Later PUT | 0.74/1.02 | 3.36/4.02 | 2.18/2.51 | native | current |
| fast | Empty | Ready | 12.21/15.28 | 13.74/17.94 | 13.21/18.81 | open | open |
| fast | Empty | Launch → reply | 12.37/15.44 | 13.92/18.09 | 13.37/19.02 | open | open |
| fast | Existing | Ready | 6.79/7.56 | 9.08/19.58 | 10.51/16.07 | native | open |
| fast | Existing | Launch → reply | 6.95/7.87 | 9.32/19.77 | 10.69/16.28 | native | open |
| fast | New shard | Ready | 381.53/441.31 | 1158.38/1243.36 | 1149.62/1282.99 | native | open |
| fast | New shard | Launch → reply | 394.21/456.24 | 1182.11/1270.55 | 1170.76/1305.08 | native | open |
| fast | New shard | First PUT | 11.66/15.30 | 25.60/38.88 | 22.48/29.21 | native | current |
| fast | New shard | Later PUT | 0.68/0.97 | 3.45/3.91 | 2.26/2.72 | native | current |
| fast | Reopen | Ready | 39.23/78.53 | 376.77/412.50 | 385.15/476.14 | native | open |
| fast | Reopen | Launch → reply | 50.52/90.09 | 398.78/433.29 | 404.67/498.64 | native | open |
| fast | Reopen | First PUT | 9.92/13.84 | 21.54/26.77 | 19.14/22.83 | native | current |
| fast | Reopen | Later PUT | 0.74/1.03 | 3.44/4.60 | 2.21/2.55 | native | current |

## Server CPU

Separate 12-start runs, 96 later requests per cell. Units are p50/p95
CPU ms, excluding the client. Ready includes CPU from live server
processes and their already waited-for children at Linux tick
resolution (10 ms for the latter). Request CPU uses process clocks
for the dedicated server group, including all threads and any new
live processes. Short-lived helpers created and reaped entirely inside
a request can escape observation. Reported CPU and wall percentiles
are independent.

| Build | Storage | Interval | Native | Manifest | Current |
|---|---|---|---:|---:|---:|
| release | Empty | Ready | 8.61/9.49 | 13.22/17.23 | 14.49/23.34 |
| release | Existing | Ready | 6.35/8.10 | 10.77/16.17 | 10.88/96.34 |
| release | New shard | Ready | 355.09/440.30 | 566.14/684.41 | 581.47/667.08 |
| release | New shard | First PUT | 10.40/31.61 | 22.21/25.01 | 19.09/24.86 |
| release | New shard | Later PUT | 0.34/0.64 | 2.93/4.75 | 1.75/2.20 |
| release | Reopen | Ready | 39.48/65.86 | 151.27/181.74 | 150.12/160.32 |
| release | Reopen | First PUT | 9.90/12.72 | 20.43/23.62 | 17.99/26.14 |
| release | Reopen | Later PUT | 0.33/0.45 | 2.84/3.30 | 1.76/2.20 |
| fast | Empty | Ready | 8.89/9.62 | 13.91/17.11 | 12.65/53.93 |
| fast | Existing | Ready | 6.61/7.55 | 11.78/14.95 | 13.20/22.76 |
| fast | New shard | Ready | 360.51/505.21 | 1159.73/1207.56 | 1139.18/1240.03 |
| fast | New shard | First PUT | 10.32/16.35 | 21.23/33.75 | 18.80/21.85 |
| fast | New shard | Later PUT | 0.32/0.50 | 2.99/3.38 | 1.83/2.19 |
| fast | Reopen | Ready | 37.96/45.20 | 370.86/434.42 | 372.14/414.01 |
| fast | Reopen | First PUT | 9.98/13.26 | 19.89/24.50 | 18.13/21.11 |
| fast | Reopen | Later PUT | 0.34/0.46 | 3.01/3.44 | 1.87/2.15 |

During the first release worker restore, already exited children
accounted for median CPU of 310 ms on native, 425 ms on the manifest
and 430 ms on the alternate. All three medians fell to zero on
reopen. This attributes work to child processes, without identifying
individual functions. The next comparison should profile worker
restoration apart from opening the control and cache files.

## Matched contract

* Each arm starts in a fresh private directory. Empty creates control
  and cache files. Existing reopens those files. Both first public
  calls require the same `/healthz` result. Stock SQLite then seeds
  identical worker and active rows offline. New shard restores the
  worker without an existing artifact or shard. Reopen restarts
  against the same directory after nine commits. Filesystem caches
  are available. No deployment endpoint or production files are used.
* The [driver](tests/dd_integrated.py) alternates every permutation
  twice per 12-start block. It posts distinct six-byte strings to
  worker `w`, binding `KV`, key `k` on shard 10. Require exact
  echoed bytes and the expected rowid, typed value, revision and floor
  through version 18. Stock reopens copies of the database and WAL
  without SHM, checks integrity and verifies the untouched tables.
* Both use DD's WAL, FULL and foreign-key settings. Native now creates
  the state schema in one durable transaction. DD's standalone staging
  lets the provider provision the shard before checking its schema.
  Separate syscall probes checked successful syncs and recovered every
  acknowledged write. All five executables synced the shard WAL three
  times on the first write, twice on the first reopened write and once
  per later write. Including other descriptors, native used 8, 3 and
  1 syncs. Both standalone arms used 11, 4 and 1. No barrier was removed.
* Native is DD's optimized native server with SQLite 3.46.1, built once
  and measured alongside each profile. Standalone uses goosew v2026.6-2
  direct memory64 Wasm and wtime-aot v0.17.4 on Linux x86-64. Both
  profiles checked all 22 bindings and static ELF output. These numbers
  cover the service and runtime, not isolated engine time. Other SQL,
  device durability, supervision and cutover remain outside this gate.
