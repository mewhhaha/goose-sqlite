"""Fail closed on missing tests, skips, expected failures or a blocked candidate."""
import importlib
import sys
import unittest

REQUIRED = {
    "dd-scatter": ("dd_scatter", {"TestScatter": "populated"}),
    "dd-grouped-kv": ("dd_grouped_kv", {"TestGroupedKV": "split mixed limits space cuts memory competing full_cuts capacity churn"}),
    "dd-reuse": ("dd_reuse", {"TestRestart": "tail reset refuse cuts window append cycles restart_cuts sync regions"}),
    "dd-survivor": ("dd_survivor", {"TestSurvivor": "append zero busy repeat damage io split locked split_damage repair_exit stock_writer capacity long_exit invalid_base"}),
    "dd-raw": ("dd_raw", {"TestRaw": "single group mixed guard pages split interrupted trigger unknown_trigger"}),
    "dd-split": ("dd_split", {"TestSplit": "compact window bad_compact bad_window snapshot snapshot_limit rowid_order prefix prefix_binding prefix_limit prefix_revision"}),
    "dd-tree": ("dd_tree", {"TestTree": "rowid index limit kv deep_kv promoted split_cuts merge_cuts floor_cuts growth_io"}),
    "dd-ranges": ("dd_ranges", {"TestRanges": "reads generation damage bounds busy cancel transfer checksum guarded lookup"}),
    "dd-window": ("dd_window", {"TestWindow": "cache_read kv_read shard_catalog ceiling siblings floor transition group_transition extent large_kv revision_map revision_dense revision_damage revisions revision_runs writer_prefix writer_growth high_offset space_limit space_refusal interrupt"}),
    "dd-recycle": ("dd_recycle", {"TestRecycle": "cache shard index reject"}),
    "dd-cache": ("dd_cache", {"TestCache": "bridge expiry race revision overlap readers cancel bounds reuse evictions index collapse capacity deep bad_index interrupted large_recovery front admission suspended mixed"}),
    "dd-bootstrap": ("dd_bootstrap", {"TestStartup": "stock visibility rollback checkpoint owner damage scans generation unlock"}),
    "dd-storage": ("dd_storage", {"TestStorage": "attach routes prefixes memory_tail maxima reject race creation migration_wal rebuild resize"}),
    "dd-provision": ("dd_provision", {"TestProvision": "new migration reject compete pinned creation_cuts torn wal_cuts stock_start first_generation resize control_tail"}),
    "dd-deploy": ("dd_deploy", {"TestDeployment": "tokens token_race token_bounds token_indexes token_cuts settings publish stock_overflow bad_chain growth capacity record_bound mixed_growth rollback_source restore failure contention listing list_limit withdraw withdraw_cuts interrupted overflow_cuts checkpoint_cuts"}),
    "dd-checkpoint": ("dd_checkpoint", {"TestCheckpoint": "truncate busy refusal dd faults interrupt live_cuts mixed attach_busy attach_timeout first_open reset_sequence waiting_writer"}),
    "dd-observer": ("dd_observer", {"TestObserver": "persistent external local cancel isolation pinned busy schedule", "TestLane": "stock local capture payload failed_release", "TestMemory": "point notify transfer revision race counter"}),
    "dd-write": ("dd_write", {"TestBound": "commands reconcile grouped inbox worker mixed handoff abort invalid random growth bounds reuse extent cold_write writer_busy", "TestInterruption": "kill fault"}),
    "dd-sql": ("dd_sql", {"TestOwner": "link relocate frames memory_open cold owners capacity pin busy reject bindings batch checkpoint publish unlock_fault"}),
    "wal-growth": ("wal_growth", {
        "TestGrowthWrite": "table index first interrupt",
        "TestResize": "stock_table stock_index goose_table goose_index kill faults short missing",
        "TestGrowthPassive": "pinned zero race partial",
        "TestGrowthSequence": "limit",
    }),
    "wal-regions": ("wal_regions", {
        "TestRegionRecovery": "rebuild space backfill",
        "TestRegionWriter": "second third lookup_edges bound interrupt space remap_failure",
        "TestRegionPassive": "marks race damage",
    }),
    "wal-generation": ("wal_generation", {"TestGeneration": "truncate conflict cold goose_reset randomized", "TestFirstCrash": "kill faults short bad_header"}),
    "wal-reset": ("wal_reset", {"TestReset": "stock refuse cuts failures rollover passive_handoff"}),
    "wal-passive": ("wal_passive", {"TestPassive": "pins zero competing writer racing_commit cuts errors randomized"}),
    "wal-checkpoint": ("wal_checkpoint", {"TestCheckpoint": "full reset busy reject cuts faults"}),
    "wal-recover": ("wal_recover", {"TestScan": "boundaries first_prefixes malformed reject regions", "TestRebuild": "lease reserved tails ownership interrupt writer_crash"}),
    "wal-write": ("wal_write", {"TestWrite": "publish stale region kill io short directory"}),
    "wal-append": ("wal_append", {"TestAppend": "recovery refuse positions"}),
    "wal-reader": ("wal_live", {"TestLiveReader": "dd_checkpoint killed_reader spill detached assign allocated_checkpoint assignment_faults assignment_race database_only zero_busy zero_race zero_damage"}),
    "wal-copy": ("wal", {"TestWal": "prefixes reuse damage opposite_endian dd_spill"}),
    "dd-candidate": ("dd_candidate", {"CandidateContract": "routed_group index_trace group group_outer_failure cache cache_cut overflow_recovery cache_renewal memory memory_cuts repeated_recovery all_shards reader_isolation busy_schedule reserve_and_upgrade pending_window mixed_writers"}),
    "linux": ("linux_io", {
        "TestLinuxIO": """commit batch batch_rollback stock_owners goose_owners kill_reopen interrupted_recovery
                          killed_stock_writer refusals kernel_faults extension extension_cuts extension_faults stock_extension_replay index_growth large_journal""",
    }),
    "kernel-oracle": ("locks", {
        "TestKernelOracle": "writer_and_pending stock_reader_prevents_upgrade",
    }),
    "transaction": ("transaction_test", {
        "TestTransaction": "commit_and_busy every_commit_cut recovery_cuts extension_torn index_torn",
    }),
    "offline": ("test", {
        "TestPager": "kv_index_and_floor fragmented_index stock_round_trip stock_hot_journal_recovery stock_spill_replay free_reuse free_corruption bad_journal rejected_changes shard_growth_bounds index_limits random_indexes",
        "TestReader": """dd_and_all_serial_types page_sizes_and_wide_header overflow_boundaries
                         unsupported_images_and_values headers record_errors cycles_and_truncated_links""",
        "TestWriter": """goose_to_sqlite_and_back sqlite_to_goose_to_new_image capacity interior_growth write_overflow writer_limits
                         invalid_arguments_emit_no_image""",
    }),
    "reference": ("dd_oracle", {
        "StockContract": """dd_operations memory_group goose_shard_reopen stage_stock_shard backup_snapshot busy_rollback_and_retry
                            process_kill_and_legacy_reopen""",
    }),
}


def flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from flatten(item)
        else:
            yield item.id()


def main(gate):
    if gate == "replacement":
        print("BLOCKED B1–B7 · bounded WAL and rollback fixtures, bound DD KV batches. Full DD statements, supervised native scheduling, general WAL reset, device durability and full cutover remain unverified.")
        return 2
    module, groups = REQUIRED[gate]
    required = {f"{module}.{group}.test_{name}" for group, names in groups.items()
                for name in names.split()}
    suite = unittest.defaultTestLoader.loadTestsFromModule(importlib.import_module(module))
    ids = set(flatten(suite))
    if required - ids:
        raise SystemExit(f"Missing tests: {sorted(required - ids)}")
    print("Running", gate, "gate", flush=True)
    report = unittest.TextTestRunner(verbosity=2).run(suite)
    if (not report.wasSuccessful() or report.skipped or report.expectedFailures
            or report.testsRun != len(ids)):
        raise SystemExit("Incomplete or failing test gate")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
