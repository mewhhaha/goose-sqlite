// Independent native C stock SQLite 3.46.1 oracle/benchmark worker.
// Speaks the same persistent line protocol as out/dd-sql disposable-checkpoint.
// Test-only harness; never linked into any shipped Goose binary.
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sqlite3.h>

static const char *SQL_FLOOR =
    "SELECT version FROM state_floor WHERE singleton = 1";
static const char *SQL_KV_FETCH =
    "SELECT value FROM worker_kv WHERE worker = ? AND binding = ? AND key = ? AND deleted = 0";
static const char *SQL_RESERVE =
    "UPDATE state_floor SET version = MAX(version, ?) + ? WHERE singleton = 1";
static const char *SQL_UPSERT =
    "INSERT INTO worker_kv (worker, binding, key, value, encoding, deleted, version) "
    "VALUES (?, ?, ?, ?, ?, ?, (SELECT version FROM state_floor WHERE singleton = 1) - ?) "
    "ON CONFLICT(worker, binding, key) DO UPDATE SET value = excluded.value, "
    "encoding = excluded.encoding, deleted = excluded.deleted, version = excluded.version "
    "WHERE excluded.version > worker_kv.version";
static const char *SQL_REV[3] = {
    "SELECT COALESCE(MAX(version), 0) FROM worker_kv",
    "SELECT COALESCE(MAX(version), 0) FROM memory_state",
    "SELECT COALESCE(MAX(max_version), 0) FROM memory_meta",
};

static void exec_simple(sqlite3 *db, const char *sql) {
    char *err = NULL;
    int rc = sqlite3_exec(db, sql, NULL, NULL, &err);
    if (rc != SQLITE_OK) {
        fprintf(stderr, "sqlite_exec(%s) failed: %s\n", sql, err ? err : "?");
        abort();
    }
}

static int64_t query_i64(sqlite3 *db, const char *sql) {
    sqlite3_stmt *s = NULL;
    assert(sqlite3_prepare_v2(db, sql, -1, &s, NULL) == SQLITE_OK);
    assert(sqlite3_step(s) == SQLITE_ROW);
    int64_t v = sqlite3_column_int64(s, 0);
    sqlite3_finalize(s);
    return v;
}

int main(int argc, char **argv) {
    assert(argc == 2);
    assert(strcmp(sqlite3_sourceid(),
                  "2024-08-13 09:16:08 c9c2ab54ba1f5f46360f1b4f35d849cd3f080e6fc2b6c60e91b16c63f69aalt1") == 0);
    sqlite3 *db = NULL;
    assert(sqlite3_open(argv[1], &db) == SQLITE_OK);
    exec_simple(db, "PRAGMA journal_mode=WAL");
    exec_simple(db, "PRAGMA synchronous=FULL");
    exec_simple(db, "PRAGMA foreign_keys=ON");
    assert(query_i64(db, "PRAGMA synchronous") == 2);
    assert(query_i64(db, "PRAGMA foreign_keys") == 1);

    char line[128];
    while (fgets(line, sizeof(line), stdin)) {
        size_t n = strlen(line);
        while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
        if (!strcmp(line, "floor")) {
            printf("%lld\n", (long long)query_i64(db, SQL_FLOOR));
        } else if (!strcmp(line, "revisions")) {
            int64_t f = query_i64(db, SQL_FLOOR);
            for (int i = 0; i < 3; i++) {
                int64_t m = query_i64(db, SQL_REV[i]);
                if (m > f) f = m;
            }
            printf("%lld\n", (long long)f);
        } else if (!strcmp(line, "fetch")) {
            sqlite3_stmt *s = NULL;
            assert(sqlite3_prepare_v2(db, SQL_KV_FETCH, -1, &s, NULL) == SQLITE_OK);
            assert(sqlite3_bind_text(s, 1, "w", 1, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_text(s, 2, "b", 1, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_text(s, 3, "k", 1, SQLITE_STATIC) == SQLITE_OK);
            int rc = sqlite3_step(s);
            if (rc == SQLITE_ROW) {
                const void *blob = sqlite3_column_blob(s, 0);
                int blen = sqlite3_column_bytes(s, 0);
                printf("%d\n", blen);
                if (blen > 0) assert(fwrite(blob, 1, (size_t)blen, stdout) == (size_t)blen);
            } else {
                assert(rc == SQLITE_DONE);
                printf("-1\n");
            }
            sqlite3_finalize(s);
        } else if (!strcmp(line, "one")) {
            exec_simple(db, "BEGIN IMMEDIATE");
            sqlite3_stmt *sr = NULL;
            assert(sqlite3_prepare_v2(db, SQL_RESERVE, -1, &sr, NULL) == SQLITE_OK);
            assert(sqlite3_bind_int64(sr, 1, 1) == SQLITE_OK);
            assert(sqlite3_bind_int64(sr, 2, 1) == SQLITE_OK);
            assert(sqlite3_step(sr) == SQLITE_DONE && sqlite3_changes(db) == 1);
            sqlite3_finalize(sr);

            sqlite3_stmt *su = NULL;
            assert(sqlite3_prepare_v2(db, SQL_UPSERT, -1, &su, NULL) == SQLITE_OK);
            assert(sqlite3_bind_text(su, 1, "w", 1, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_text(su, 2, "b", 1, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_text(su, 3, "k", 1, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_blob(su, 4, "single", 6, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_text(su, 5, "text", 4, SQLITE_STATIC) == SQLITE_OK);
            assert(sqlite3_bind_int64(su, 6, 0) == SQLITE_OK);
            assert(sqlite3_bind_int64(su, 7, 0) == SQLITE_OK);
            assert(sqlite3_step(su) == SQLITE_DONE && sqlite3_changes(db) == 1);
            sqlite3_finalize(su);

            int64_t reserved = query_i64(db, SQL_FLOOR);
            exec_simple(db, "COMMIT");
            int64_t after = query_i64(db, SQL_FLOOR);
            assert(after == reserved);
            printf("%lld\n", (long long)after);
        } else if (!strcmp(line, "checkpoint")) {
            int log_f = -1, ckpt_f = -1;
            assert(sqlite3_wal_checkpoint_v2(db, "main", SQLITE_CHECKPOINT_TRUNCATE, &log_f, &ckpt_f) == SQLITE_OK);
            assert(log_f == 0 && ckpt_f == 0);
            printf("0\n");
        } else {
            fprintf(stderr, "unknown command: %s\n", line);
            abort();
        }
        fflush(stdout);
    }
    sqlite3_close(db);
    return 0;
}
