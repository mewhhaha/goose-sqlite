# DD storage readiness

**Replacement remains blocked.** Scope is [DD ca6dff2](https://github.com/mewhhaha/dd/tree/ca6dff2f2a5a09cafd2ce8e27f53ab5fccdcbeae/src)
with stock SQLite 3.46.1. Run `scripts/check.sh fast` and `scripts/check.sh release`.
Both verify the source archive and run [the inventory](scripts/dd_inventory.py).
`out/dd-operations.json` records each exact literal, source sites, recognized
plan or explicit gap. This covers 77 sites and 62 distinct runtime literals
across dd_storage, dd_worker, dd_scheduler and sqlite/host. It excludes the
storage benchmark and three owner-only extensions. Static counts measure
coverage of the pinned spellings, not runtime frequency or arbitrary SQL.

| Runtime path | Supported within [SPEC](SPEC.md) limits | Evidence and gaps |
| --- | --- | --- |
| Startup | WAL, FULL, foreign keys on the fixed schema, ten CREATE checks, floor seed, floor and three maxima | dd-provision, dd-storage, dd-window. Exact schema and supported migrations only. |
| KV | Value, tuple, prefix and cursor list. IMMEDIATE, reserve, floor, upsert, commit and rollback | dd-write, dd-grouped-kv, dd-scatter. Includes tombstones and ordered coalescing. |
| Cache | Get, upsert and key delete | dd-cache. The original expiry lookup and delete can race refresh. Conditional expiry is opt-in. |
| Memory reads | Version, snapshot, initial items, point, exact item, prefix continuation and command receipt | dd-ranges, dd-observer, dd-split and [stock HTTP comparison](tests/dd_prefix_live.py). Complete prefix up to 1,024 live rows and 512 KiB of projected data. |
| Memory writes | Conditional floor and increment RETURNING, state upsert and delete, meta upsert, command and outbox inserts, SAVEPOINT, ROLLBACK TO and RELEASE | [dd-raw](tests/dd_raw.py) executes the pinned worker body with the memory64 owner. Compact shards and local Memory roots only. The ordinary composed dispatcher still uses the typed grouped adapter. |
| Deployment control | History and active publication, restore, detail, worker match, rollback lookup and reactivation, undeploy, expiry and both history lists | dd-deploy. At most 341 projected summaries. No control freelist. |
| Deploy tokens | Insert, list, detail, delete, hash lookup and conditional use increment | [dd-deploy](SPEC.md#deploy-token-storage), real staged DD callers. One leaf per tree. HTTP authorization pending. |

All 62 pinned runtime literals are recognized at 77 source sites. This
count includes six token shapes tested at the storage boundary. Of the previous 17 gaps, prefix continuation and all ten Memory transaction statements now have direct tests. On SQLite provider 432f802 the ordinary
registered server returned 503 for authenticated deployment listing and
undeploy on a stock-created control database. The active pointer remained
on disk. Restoring an already expired temporary deployment entered DD's
one-second cleanup retry. Stock DD returned 200 and removed both pointers.
The [admin gate](tests/dd_admin.py) uses the same storage callers with
the registered owner and an independently running stock DD server. It
requires identical deployment JSON, expiry cleanup, repeated undeploy,
restart, rollback, public responses and stock reopen. Both servers start
from copies of one stock control with its temporary deadline moved into
the past. The SQL test also covers a concurrent replacement and no-op writes.

**Next executable gap.** Exercise the HTTP policy for issuance, lookup, use
accounting and revocation against stock with competing requests. Preserve
the original checks on expiry and limits. Separately test the actual native
worker queue, acknowledgments and cancellation against the same raw SQL
contract before treating the staged worker as a replacement.

## Release boundaries

Use the [ordinary native gate](SPEC.md#ordinary-native-dd-gate) with its
pinned providers and stock DD executable. Linux x86-64 memory64 registration
binds 22 imports. The unregistered memory32 and memory64 probes still stop
at sql_open. The staged host changes dispatch and supervision. Require
production worker ownership, cancellation, shutdown and recovery without
replay before cutover. Verify the intended device and filesystem under
power loss, general concurrent reset and a reversible stock rollback.
Process kills and failed syscalls cover only local recovery.

Keep the [live capacity envelope](SPEC.md#live-capacity-envelope), including
4096-byte pages, 64 dirty KV pages, 12 dirty cache pages, 12,254 active
frames and a 128-page control catalog. Refuse over-budget work. No
production deployment or general SQL support. `scripts/check.sh replacement`
must continue to exit 2 while these gates remain open.
