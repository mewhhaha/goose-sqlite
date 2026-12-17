# Working on goose-sqlite

Plan both the next independently verifiable slice and its long-term role before changing code. State why you are skipping any shortcut that would duplicate, delay or force rework of the durable design. Keep commits small and tested.

This is a greenfield project. Re-architect freely, break internal APIs and remove superseded code when that reduces long-term effort. Preserve standard SQLite interoperability, DD's externally observable storage behavior and the mandatory direct Goose AOT path. Update SPEC.md, tests and consumer fixtures together. Never preserve a provisional shim solely because it shipped.

- **Near term.** Keep the offline reader and fresh-image gate green. Maintain the independently pinned SQLite and DD harness, the compatibility matrix, direct-backend blocker probes and cold-build/workload measurements. Make unsupported or skipped cases explicit. The reference adapter belongs to tests only.
- **Long term.** A scoped, opt-in DD storage implementation must support its six state tables, primary indexes, pager, atomic commit and recovery, contention, concurrency, versioning and Memory/outbox semantics. Use the same consumer contract to compare the candidate and stock results. Require verified legacy rollback/reopen before recommending a switch. Avoid a general SQL frontend until the consumer contract needs it.

Ship only pure Goose. Compile through goosew --target wasm-direct then wtime-aot --backend x64. No C backend fallback. Keep stock SQLite an independent test oracle. Use disposable fixtures only. Keep this repo private and do not deploy or change DD defaults.

After every coherent increment (including a specification, harness or reproducible blocker), commit and push early to main in the private mewhhaha/goose-sqlite repository. Verify the remote SHA. Never force-push, overwrite others' work, publish private fixtures or secrets, or push to consumer or toolchain repositories. If blocked, preserve the commit locally and promptly report the exact blocker.

## Runtime target

Beat stock SQLite on comparable storage operations and stock native DD
on the corresponding requests. Use the [runtime matrix](RUNTIME.md)
for performance work. Report each stock win and treat inconclusive
results as no win. Preserve the unmodified workload, exact results,
independent statement visibility, validation, locking, syncs and
recovery. Keep losing experiments out of ordinary builds.
