# DD storage handoff v1

Pin the exact goose-sqlite commit with this file. The [22-function inventory](vendor/dd-abi/sql_abi.tsv) and [goose-linux registration](https://github.com/mewhhaha/goose-linux/blob/a924f78a928d099e72ebe04a39282355494b4c83/integration/sql_registration.py) are the signature and build boundaries. Compile DD ca6dff2 and Scriptw cb96273 in a disposable tree. Stage the original sqlite/host.goose with scripts/dd_link.py, preserve all provider type checks and lower the three transient memory helpers before native linking. Reject a residual SQL or helper import. Changes to queue ownership, signatures or buffer lifetimes require a new contract version and a rerun in both profiles.

## Ownership

- One serialized Goose executor owns each handle, its auxiliary observer, transaction, counters, local pin and statement. A positive handle is local to the owning registry and never reused. Never dispatch a handle to a copied registry. Exchange owned request and reply bytes with generation-checked routing. Host addresses and Wasm pointers never cross instances.
- Allow one outstanding statement per connection. Copy text and blobs during bind and copy results before next, finish, rollback or close. Keep a write loan on the same owner from BEGIN IMMEDIATE through COMMIT or ROLLBACK. Publish success only after synchronization, index publication and lock release. On an uncertain failure retire the handle and reconcile stored identity before retrying.
- Register writes before making them visible. Register a Memory callback before testing the local bit or dropping a transferred pin. Only the scheduler may accept a transfer matching the entity and expected revision. The event loop handles a transfer directly. A local lane releasing a point pin must notify when sql_memory_unpin returns nonzero. A trap, cancellation or enqueue failure must have exactly one release owner.
- Stop admission, join senders, drain queued work, registrations and pins, finish borrows, close observer then primary and retire IDs. Invalidate scheduler memo tables when rebinding shards. A checkpoint is independent of close.

## Linux completion gate

Linux owns env.dd_completion_fd() → i64 and env.dd_notify() → void. They must reference one live pollable object shared by all senders and the receiver. Initialize before dispatch, publish a completion before signaling and drain before polling the queue. Coalesced signals are normal. A wake count cannot substitute for consuming the queue. Prove no missed wake on enqueue during drain, release after cancellation, transfer, trap and shutdown. Close after joins only.

Run the [owner](SPEC.md#opt-in-dd-memory64-owner), [Memory](SPEC.md#dd-memory-point-ownership) and [checkpoint](SPEC.md#dd-owner-checkpoint) commands before composing the native gate. Require a disposable full launch, transactional deployment publication, interrupted checkpoint, stock reopen and active-generation restore after native restart. Compare all typed rows, schema, indexes and integrity. A native link alone does not pass this gate. The current serialized test uses a local Linux eventfd. Native cross-worker registration, other non-SQL host services, broad SQL and device durability remain blocked.

## Control handoff for Linux L40

The [deployment checkpoint](https://github.com/mewhhaha/goose-sqlite/commit/5d463995de3dc86b4989586f42c41ab2f7e1e56a) preserves the v1 signatures and wakeup ownership. To reproduce against [Linux 5a66fd2](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/SQL_ABI.md#control-database-handoff), pin this revision of goose-sqlite or later after review. Use the same archive file list as L39. Include the entire sqlite directory. The staged source already imports DD's control functions. Do not add another set of definitions.

The [storage checkpoint](https://github.com/mewhhaha/goose-sqlite/commit/9ef7dcd089d2e0c565f539a831b7a9cf24ca1026) changes the review counts in tests/dd/sql_trace.goose. For L36 strip all five write, four checkpoint, two control-init and one storage-init assignments. Linux 5a66fd2 still pins 2bb7bbe for its own SQL tests. Its source audit should reject this revision until those counts and the new entry point are reviewed. Before enabling a control-only trace, strip all four assignments in startup. Then the earlier four write, three checkpoint and one conditional control grant checks apply. For the disposable L40 gate, allow both capabilities only in `deployment` on a private, granted directory. The interruption test also needs both in `disposable-cut`. Never enable them globally in the server. Use [the strict executable test](tests/dd_restart.py) instead of asserting that all seven plans fail. Keep the original unsupported cases covered in [dd-deploy](SPEC.md#dd-control-publication-and-restart).

The control invocation takes `disposable-control control.db OP ID WORKER SOURCE` after the runner's argument separator. Pass empty strings for unused arguments. Use save for the fixture's Scriptw public worker, rollback to switch history, restore for the nine-column framed result, get for detail JSON, and checkpoint for TRUNCATE. The original L40 fixture uses a stock-provisioned catalog. This repository also exercises fresh Goose creation and sidecar restoration without a priming UPDATE. A missing WAL fails closed by default. The [provisioning gate](SPEC.md#dd-control-provisioning) permits init and start-save only on control.db. The separate storage invocation takes `disposable-storage init|put|checkpoint [KEY ...]` on a disposable (--allow-files .) root. It calls storage_init with an empty relative directory and routes worker/binding keys through the actual DD router. Permit the four startup assignments together only for that invocation. Respect its per-file commit boundaries. Never insert a prefix into a caller-supplied path or accept a different data root implicitly.

The composed Linux registration resolves the SQL provider, completion imports and L44 platform functions. That L44 configuration stops at `env.dd_guest_reset(i64,i64,i64,i64) → i64`. The [private selector](tests/dd_native.py) uses the [Linux L46 local guest registry](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/integration/guest_owner.goose). Its handles belong to one executor. The full launcher must arrange acquisition by module identity in the destination worker and support cold loads and eviction while other lanes serve. Never send a local guest ID or driver address as a globally valid handle.

The next native test must run the full bound candidate on loopback, cancel work during shared wakeup, checkpoint with live readers, restart the candidate and stock server on copies and compare active IDs and public responses. Keep full-service admission disabled while any required host service, provisioning path, schema operation or real scheduling test is missing.

### Cache and shared core handoff

The v1 SQL signatures and Linux-owned completion descriptor are unchanged. To stage this revision include `scripts/dd_cache_stage.py`, `tests/dd/cache.goose`, the full SQLite module tree and the pinned DD HTTP, JS and platform sources read by that selector. Use the reviewed storage grants above. The JS Cache API and front-cache statements execute synchronously on the SQL owner. A delayed HTTP response retains request metadata in a DD pool slot, never a SQL handle, observer lease or pinned WAL reader. On disconnect release the slot and ignore subsequent results for the old stream ID. The dedicated gate tests the actual DD branches with deterministic events. It does not deliver cache work to a native Scriptw lane.

Run [the private restart gate](scripts/dd-restart.sh) with [Linux 5a66fd2](https://github.com/mewhhaha/goose-linux/blob/5a66fd24474949f6e892d2d2bd07352cfe92c3c8/SPEC.md#l47--multiplexed-native-turns-on-the-dd-core-inbox). Both the two-worker and one-worker configurations use the same committed activation frame. The latter resolves a module key on the executor and owns two independent lanes. Neither configuration grants access to the server's data directory.

Next require a previously unseen deployment on the serving executor and a stamped storage request across suspension. Keep the SQL owner in the storage process. Copy arguments and return owned bytes through a completion carrying the generation, lane and stream identity. Publish pending state before submission, retire it once after cancellation or completion, signal the Linux-owned descriptor after publishing the result and discard late deliveries before touching a reused slot. A lost acknowledgement after WAL sync requires reconciliation. Test disconnect during a pinned read and after an unacknowledged commit, then reopen with stock DD. Do not register a reset that returns success without a real instance restore.


### Registered guest host

[Linux L55](https://github.com/mewhhaha/goose-linux/blob/45dcc259855d6fc68da6fc31ab369690bdf74000/integration/full_guest.py) registers executor-local guest lifecycle calls including reset. [The registered diagnostic](SPEC.md#registered-native-dd-storage) now binds this worktree. With the pinned codec and HTTPS owners the full launch still lacks five crypto imports. Omitting HTTPS adds six HTTP imports. Without codecs the negative control also requires the three encoder imports to remain unresolved. Keep the SQL owner in the storage process after fork. [The one-shard write probe](SPEC.md#suspended-native-kv-writes) exercises generation teardown, queue cancellation and unacknowledged writes. Import `sqlite.lane` on the storage supervisor only. Reserve before enqueue and cancel on enqueue failure. Bind the stamp to copied request bytes and keep the DB handle local. Claim on dispatch. Finish only after COMMIT or ROLLBACK. Stop drains claimed jobs and invalidates unclaimed envelopes. A stale stamp cannot resume or release a newer lane. An uncertain write requires recovery before replay. The owner marks the pending write once. Do not register it again in the scheduler.

### SQL worker boundary

The [staged four-worker test](SPEC.md#four-worker-sql-dispatcher) uses Linux's existing process queues and completion descriptor. No guest import is added. Fork before opening storage. Keep the observer, admission counters, pin ownership and ordered stamps on the supervisor. Each shard has one claimed group at a time. Send copied bytes, a logical shard identity and a completion token through SqlJob. The test uses one-based shard numbers in the db field and the first stamp's serial as the token within one generation. Each worker resolves its own handle for the job. Never send an executor-local SQL handle across the queue.

Publish SqlDone before notifying. Match the token to the entire claimed vector and assign deliveries by original position. A disconnect after dispatch suppresses that reply while retaining the revision and registration. A dispatched Memory point retains its registration through read release or cancellation drain. A failed join or lost acknowledgement must retire the affected generation. The supervisor checks worker liveness while awaiting completion. Whole-host failure discards the in-memory token space. Reopen with fresh queues and reconcile before further work.

### Linux lifecycle and recovery handoff

[Linux L52](https://github.com/mewhhaha/goose-linux/blob/26b3da6d63013fa43017d71cb7ddc56120934168/SQL_ABI.md) specifies lazy owner slots. The SQLite owner allocates all three arrays together after fork as of b77a40b. Skip L52's temporary registry rewrite when consuming this version. The writable four-worker probe uses L55, distinct from Linux's read-only single-shard probe. Keep an abnormal child exit fatal for this runtime generation. A descriptor poll or qpoll alone does not reap a lost child. On idle intervals use a timed qget on a private, never-published type so the runtime executes its existing worker check. No new Linux import or synthetic receipt is required. The host reaps siblings and exits on failure. A timeout with live children permits another wait.

See [reconciliation](SPEC.md#reconciliation-on-restart). The outside controller must retain the request identity and evidence across process death, fence any old transport, create fresh queues and reopen before assessing the stored result. The fixture provides known prior and intended state and never resubmits a lost write. Surviving a single child exit in-process would require a Linux-owned generation-tagged failure event and retirement of any potentially damaged queues. A descriptor wakeup without failure status cannot grant that guarantee.

### Mutation receipts and ambiguous tails

The [grouped Memory probe](SPEC.md#grouped-memory-writes-on-native-workers) keeps the existing SqlJob and SqlDone queue formats and the 22 SQL imports. It runs the selected DD grouping branch on ready callback payloads and invokes a typed adapter inside the worker. Use a logical route plus a per-generation serial on the queue. Restore the shard index for DD's local arrays during decoding. Validate each command against that shard. Keep ordinal and delivery state in the supervisor. A known failure discards all provisional rows. The first wakeup must follow queue publication. Only delivered replies can trigger socket actions. Cancellation cannot erase a durable effect.

When the host exits, stop admission and fence the old queues. Preserve the original request evidence outside the failed process. The next owner must check for a concurrent writer and an unpublished WAL suffix before interpreting the live floor. A synced transaction can remain invisible in a surviving stock index. Report the unresolved state and coordinate recovery with **all** owners. Never force a reset, checkpoint, copy, or replay on a live production file. The harness uses separate disposable copies to compare first-owner recovery with the surviving stock index.

### L55 grouped callback handoff

The [compiled Memory probe](SPEC.md#compiled-scriptw-memory-callbacks) selects Linux's socket_request, await_decision, write_socket and send_guest directly from [shard_sockets.goose](https://github.com/mewhhaha/goose-linux/blob/45dcc259855d6fc68da6fc31ab369690bdf74000/integration/shard_sockets.goose). The Linux owner controls polling, FIN versus reset, guest eviction and the encoder. SQLite keeps the instance-local connection, stamps, pending registrations, validated Memory receipt and WAL evidence. No additional queue payload or host import is needed. Only the probe holds the worker after publication for deterministic interruption. The production supervisor must retain the intent outside the failed queue namespace and fence all workers before handing off a new generation. The current test controller and known shard identities do not supply that service.

### Separately pinned launcher and persistence checks

[Linux L56](https://github.com/mewhhaha/goose-linux/blob/e1707199e9fc56faf45a99bb80ef722e93554f70/integration/socket_dispatch.py) consumes the earlier 0febbd8 Memory trace, with two socket resets on prepared callback inputs. [HTTPS D33](https://github.com/mewhhaha/goose-https/blob/3042625254846eb3784cf3823b240fa482407457/DD_ABI.md#d33-full-server-js-exercise) separately reports an instrumented full server link and closed JS exercise with WebCrypto. The five unbound EVP imports in our L55 negative control are specific to its earlier HTTPS pin. The D33 JS fixture does not establish a persistent storage grant in the linked server.

The [combined gate](SPEC.md#admitted-persistent-dd-executable) uses L59's --persist registration with this source tree, the D33 register_evp selector and the pinned encoder. SQLite 8fa7fe63c8d2020500cadd0c72423470145920b8 supplies the historical nine-column rt_rollback projection. Linux 2e6084b41c638944f69b9021bc09fec5c42e05e9 pins that fix and requires rollback in its HTTP test. The bound-worker adapter first landed in SQLite 7b14e560023eda7d9f9bb963a8717fecb44775d9. Keep the earlier negative control at its original pins.

[The staged entry](scripts/dd_persistence.py) imports the existing DD connection table, scheduler, request compiler, compression workers and Linux poll adapter. The admission branch has a distinct marker and requires an active watch. It never enables a general grant on the unmodified server. The test supervisor holds command evidence across process failure. A subsequent writer can advance the shard floor. Require all saved keys, exact original revisions and BLOBs before returning retained replies. Never retry an uncertain mutation, send a local handle across a worker queue, or infer external delivery from a saved row.

For bound HTTP deployment the event loop must start the four SQL workers after completion registration and before any database open or listener. Keep that pool through Scriptw rotation. Send shard + 1 instead of the parent handle, preserving zero for shutdown. Set executor_shard to the routed number only during the open of state/shard-NN.db. Keep catalog initialization on the event loop. DD's submitted point requests use their own operation decoder. Each isolated commit uses the same item savepoint as a group and returns the bare reply expected by DD. Do not forward grouped framing to a single caller.

The composed gate requires authenticated warm rotation with bound workers. Check core retirement independently from the four persistent SQL workers and assert the same four PIDs own no inherited sockets. The deployed server uses a timed read on the same private HealthTick queue as the socket selector. Bound the main wait and the drain wait to 25 ms, checking worker status on a one millisecond timed receive when the interval expires. This wakes the wtime child status check even with a completely idle completion descriptor. A timeout carries no information about liveness. Only the host reports child failure and retires all workers. These bounds describe polling intervals, not an end-to-end deadline. Keep process-loss handling outside that failed pool and preserve callback evidence in the surviving supervisor. Never introduce another storage service or database format to implement restart.


The next integration gate should cut a bound deployment inside commit, after sync but before publication, with an independent reader pin. Require a supervised return through the ordinary launcher, a new generation watch and evidence checks before admitting a retry. Verify that an unresolved WAL tail and an unavailable receipt cannot authorize another write. The current scheduler tests prove failure detection and externally driven restart. They leave autonomous supervisor replacement, hung but live children and device-level durability open.

### Control overflow handoff

Use the [composed gate with --stock-dd](SPEC.md#oversized-deployment-differential) when re-pinning. Keep the same 22 SQL bindings. The memory64 owner copies the history source before returning from bind. The requester may release the buffer immediately. No new host import or file sidecar is needed. The 5610-byte HTTPS source reaches the ordinary authenticated deploy and rollback endpoints. A 12289-byte source fails persistence and leaves the active version intact.

For these interruption schedules only, the staged test process reads a private startup barrier from stdin before forking. Normal tests supply EOF. No request parameter exposes the selector. Kill and reap the process group, compare a stock copy without SHM and restart the native image on the original files. The ordinary host must still supervise process loss and reconcile uncertain requests. A surviving WAL record alone cannot prove HTTP delivery or device durability.

### Matched read handoff

Use SQLite `0b59d9ec11bb390b5074ac09f254c8b7a99b222d` and the
[paired commands, exact pins and counters](PERFORMANCE.md).
Keep the 22 bindings and v1 scope unchanged. Linux should count
successful read-only WAL mapping spans separately from preads when
re-pinning the read-cost gate. Preserve the same pinned stock reader,
fixture size, ordinary policy and checksums. An ordinary list and a
scoped list have different validation counts.

The next cross-provider measurement should split default JS snapshot
delivery into SQL materialization, DD encoding, descriptor transfer
and guest decode on the same 1,000-field fixture. Preserve cancellation
at reply transfer and generation checks during worker replacement.

### Memory64 mapped checksum handoff

Use SQLite `61de324ca4b111727ff335e993e2d7828b74c340` with Linux
`1d0d203a643abe5cec465d19d623fd67ed24c137`. Linux should stage the
provider's own `dd_link.intrinsics` and reject a residual
`env.dd_word_address` alongside the three existing memory primitives.
This second typed address is lowered to the same local Wasm instruction
as the byte address. No host registration or shared-memory change is
needed. Stock reader ownership, the partial-page exclusion, mapping
guard and full per-statement scans are unchanged.

From this repository, with the four existing verified paths, run

```bash
DD_MATCHED_READS=1 scripts/dd-ordinary.sh release "$linux" "$codecs" "$https" "$stock_dd"
DD_MATCHED_READS=1 scripts/dd-ordinary.sh fast "$linux" "$codecs" "$https" "$stock_dd"
```

The paired mode fixes both SQLite revisions. Omit the variable to test
current HEAD. Compare ordinary with ordinary on the 100,000-key list.
Report the retained one and 33 frames separately from checkpointed
zero frames. Keep scoped series separate. Use the original 1,000-item
point and default snapshot requests. SQLite owns SQL materialization,
B-tree and WAL costs. Linux owns the host transfer, Scriptw invocation,
guest decoding and scheduling split. Keep cancellation, reply-transfer
and worker generation checks enabled throughout.

This measurement pin keeps WRITE and CKPT held shared during the two
48-byte ordered header transfers. Keep the barrier between copies,
header checksum and scalar acquire loads on all racing paths. The
ordinary list still reads 224 base pages and validates 42 WAL prefixes.
The [four paired release trials](benchmarks/dd-reads/61de324-release.txt)
show a lower warm median in each trial. Linux should investigate first
response and high-percentile scheduling along with the default snapshot
split. Record the 1,000-field projected body and both alternating
responses to rule out accidentally timing the point path.

The separate token caller checkpoint is
`562d558c62a8d587011eb4a56c00d582af792b42`. Re-pin that revision for
further compatibility testing, retaining the measured performance pins
for reproducibility. Verify HTTP policy separately from SQL.

For the storage-side split run `scripts/dd-read-phases.sh "$linux" "$stock_dd"`.
The [phase probe](PERFORMANCE.md#storage-phase-probe) records a
212,025-byte default snapshot and 174-byte point response before guest
execution. Use the same entity, encodings and alternating reads. The
phase probe's snapshot covers every item, regardless of which key the
guest later selects.

## Retained-list first response and tail

Use SQLite `7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f` for both the
62-literal contract and the [retained list measurements](PERFORMANCE.md#retained-list-follow-up).
Keep Linux `1d0d203a643abe5cec465d19d623fd67ed24c137`,
codecs `eda743b860182a4c4433940cc51680aa1b00bca0` and HTTPS
`5e8e85621f8328757f691698e4cc4079d33e3c1e`. Use
`DD_MATCHED_READS=tail` with the ordinary commands above for the
comparison against 61de324. Run profiles sequentially from one checkout.

Linux should retain the same ten values after k090000, original guest
and default scope-off policy. Do not pre-open the 32 shards. SQLite
checks 426 complete prefixes on the first list and 42 on each subsequent
list. The task counters cover the whole server process group. They cannot
isolate guest object construction, which remains a separate Linux task.
No new registration, shared state or lock lifetime is required.

## First shard open handoff

Keep the ordinary list on the 7951dc8 pin and existing scope policy.
The [staged first-open experiment](SHARD_OPEN.md) at
72a06836c68ebdfa9e72e37510ee2e126e6e0c62 retains a mark solely inside
DD's synchronous ensure_state_shard. No new host registration is needed
to reproduce it. Do not stage this policy in ordinary DD. A peer can
commit between any two revision reads and a stock checkpoint can be
delayed by the retained mark.

The next useful host experiment is a versioned, descriptor-relative
identity check for the three live names and journal absence. Preserve
regular-file checks, no symlink following, descriptor ownership, error
reporting and permissions. Compare against fresh open/fstat/close
under the same WRITE and CKPT guards. Reject rename, unlink, replaced
WAL or SHM, inaccessible paths, unexpected journal and stale directory
owners. Never cache path results across statements. Reuse the Linux
provider for any host change. There is no parallel SQLite ABI.

The 33-frame release first request would need to recover about 7.6 ms
of CPU, roughly 24 microseconds per recheck, just to match the control
in this sample. This is a target for measurement. The one-frame case
has less checksum work to save. Re-run both profiles and all three
lengths before making a policy decision. Never merge the four reads
into one SQL transaction or warm the shards ahead of the first request.

## First-open metadata comparison

Reproduce the opt-in trial with `DD_MATCHED_READS=identity` and the
[ordinary server pins](#retained-list-first-response-and-tail).
Use `DD_LIST_PHASES=identity` for the direct release timing split.
The same physical DD schema, cursor and provider pins apply.
The four binaries are stock DD, ordinary 7951dc8, the original
72a0683 unit and the c2ad3d4 unit. The registered comparison uses
the same disposable caller for both units. Keep list scope off.

The [identity contract](SPEC.md#consolidated-first-open-identity-checks)
uses the existing Linux x64 wt_open, wt_read operation 3 and close.
The provider resolves relative single leaves with openat2 beneath the
directory. The current descriptor and newly opened peer each contribute
one 144-byte stat observation. A single check consumes the owned size
and WAL stamp alongside the device/inode comparison. The file handles,
WAL locks, barriers, headers, checksums and busy protocol are unchanged.
Both WRITE and CKPT must remain held during bulk header confirmation.
The ungated writer and first admission retain their original paths.

No additional import is needed for this trial. An fstatat-only proposal
would not establish the same read access or reproduce close failures.
Any future Linux helper must retain fresh open and cleanup semantics
for each peer, with errors distinguishable from a publication miss.
