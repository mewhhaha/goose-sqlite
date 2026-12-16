namespace sqlite;
import sqlite.kv;
import sqlite.journal;
import std;

// These are SQLite protocol steps, not runtime imports. Each storage driver
// owns the handles and completes the entire request or reports an error.
// Release must also unwind partially acquired locks and close handles.
enum Step {
    Shared, Inspect, Reserved, Pending, Exclusive, Revalidate,
    CreateJournal, WritePreimages, SyncPreimages, PublishHeader,
    SyncJournal, SyncCreated, WritePage, TruncateDatabase, SyncDatabase,
    UnlinkJournal, SyncDeleted, Release,
}

enum Io { Ok, Busy, Error, JournalPresent, ActiveWriter }

enum Outcome {
    Committed, Recovered, Busy, Rejected, Failed, RecoveryRequired, Uncertain,
}

fn lock_result(rc: Io) -> Outcome {
    if rc == Io.Busy || rc == Io.ActiveWriter { return Outcome.Busy; }
    if rc == Io.JournalPresent { return Outcome.RecoveryRequired; }
    return Outcome.Failed;
}

fn release<S>(s: S&, result: Outcome) -> Outcome {
    if s.step(Step.Release, 0, "") == Io.Ok { return result; }
    if result == Outcome.Committed || result == Outcome.Recovered || result == Outcome.Uncertain {
        return Outcome.Uncertain;
    }
    if result == Outcome.RecoveryRequired { return result; }
    return Outcome.Failed;
}

// Deletion is the DELETE-mode decision point. A failed unlink may have
// taken effect. Never tell a caller to retry an ambiguous outcome blindly.
fn finalize_delete<S>(s: S&, success: Outcome) -> Outcome {
    if s.step(Step.SyncDatabase, 0, "") != Io.Ok { return Outcome.RecoveryRequired; }
    if s.step(Step.UnlinkJournal, 0, "") != Io.Ok { return Outcome.Uncertain; }
    if s.step(Step.SyncDeleted, 0, "") != Io.Ok { return Outcome.Uncertain; }
    return success;
}

fn write_locked<S>(s: S&, tx: const ChangeSet&, nonce: u32) -> Outcome {
    var log: u8[>..] = [];
    if journal(tx, nonce, log).len != 0 { return Outcome.Rejected; }
    // Promote before creating the sidecar. A busy reader leaves no journal
    // behind and no retry has to distinguish an active journal from a hot one.
    let pending = s.step(Step.Pending, 0, "");
    if pending != Io.Ok { return lock_result(pending); }
    let exclusive = s.step(Step.Exclusive, 0, "");
    if exclusive != Io.Ok { return lock_result(exclusive); }
    let valid = s.step(Step.Revalidate, 0, tx.db.image);
    if valid != Io.Ok { return lock_result(valid); }
    if s.step(Step.CreateJournal, 0, "") != Io.Ok { return Outcome.RecoveryRequired; }
    var prefix: u8[12] = [0; 12];
    copy_from(prefix[..], log[..12]);
    for i in 12 { log[i] = 0; }
    if s.step(Step.WritePreimages, 0, log[..]) != Io.Ok
        || s.step(Step.SyncPreimages, 0, "") != Io.Ok
        || s.step(Step.PublishHeader, 0, prefix[..]) != Io.Ok
        || s.step(Step.SyncJournal, 0, "") != Io.Ok
        || s.step(Step.SyncCreated, 0, "") != Io.Ok {
        return Outcome.RecoveryRequired;
    }
    let width = tx.db.page_size;
    for number, i in tx.numbers {
        let bytes = tx.dirty[i*width..(i+1)*width];
        if s.step(Step.WritePage, (number-1)*width, bytes) != Io.Ok {
            return Outcome.RecoveryRequired;
        }
    }
    return finalize_delete(s, Outcome.Committed);
}

// Caller owns the handles on all exits. Release on failure or cancellation.
// Only a successful reservation may proceed to finish_batch.
fn begin_write<S>(s: S&) -> Io {
    let shared = s.step(Step.Shared, 0, "");
    if shared != Io.Ok { return shared; }
    let inspect = s.step(Step.Inspect, 0, "");
    if inspect == Io.ActiveWriter { return Io.Busy; }
    if inspect != Io.Ok { return inspect; }
    return s.step(Step.Reserved, 0, "");
}

fn prepare_locked<S>(s: S&, batch: Batch, nonce: u32, reserved: i64&) -> Outcome {
    var original: u8[>..] = [];
    if s.read_base(original) != Io.Ok { return Outcome.Failed; }
    let db, err = open(original[..]);
    if err.len != 0 { return Outcome.Rejected; }
    var tx = ChangeSet { db: db, .. };
    if stage_batch(tx, batch, reserved).len != 0 { return Outcome.Rejected; }
    return write_locked(s, tx, nonce);
}

fn commit_batch<S>(s: S&, batch: Batch, nonce: u32, committed_floor: i64&) -> Outcome {
    let rc = begin_write(s);
    if rc != Io.Ok { return release(s, lock_result(rc)); }
    return finish_batch(s, batch, nonce, committed_floor);
}

fn finish_batch<S>(s: S&, batch: Batch, nonce: u32, committed_floor: i64&) -> Outcome {
    var reserved = 0;
    let status = prepare_locked(s, batch, nonce, reserved);
    let result = release(s, status);
    if result == Outcome.Committed { committed_floor = reserved; }
    return result;
}

// Inspect must distinguish a writer holding RESERVED from an abandoned
// journal. Recovery does not take RESERVED. Recheck under EXCLUSIVE.
fn recover_locked<S>(s: S&) -> Outcome {
    let shared = s.step(Step.Shared, 0, "");
    if shared != Io.Ok { return lock_result(shared); }
    let inspect = s.step(Step.Inspect, 0, "");
    if inspect == Io.Ok { return Outcome.Rejected; }
    if inspect != Io.JournalPresent { return lock_result(inspect); }
    let pending = s.step(Step.Pending, 0, "");
    if pending != Io.Ok { return lock_result(pending); }
    let exclusive = s.step(Step.Exclusive, 0, "");
    if exclusive != Io.Ok { return lock_result(exclusive); }
    if s.step(Step.Inspect, 0, "") != Io.JournalPresent { return Outcome.Failed; }
    var image: u8[>..] = [];
    var undo: u8[>..] = [];
    var restored: u8[>..] = [];
    if s.read_base(image) != Io.Ok || s.read_journal(undo) != Io.Ok {
        return Outcome.RecoveryRequired;
    }
    if restore_snapshot(image[..], undo[..], restored).len != 0 {
        return Outcome.RecoveryRequired;
    }
    let db, err = open(restored[..]);
    if err.len != 0 || !fixed_layout(db) { return Outcome.RecoveryRequired; }
    for i in db.pages {
        let offset = i * db.page_size;
        let original = restored[offset..offset + db.page_size];
        if original != image[offset..offset + db.page_size]
            && s.step(Step.WritePage, offset, original) != Io.Ok {
            return Outcome.RecoveryRequired;
        }
    }
    if image.len > restored.len && s.step(Step.TruncateDatabase, restored.len, "") != Io.Ok {
        return Outcome.RecoveryRequired;
    }
    return finalize_delete(s, Outcome.Recovered);
}

fn recover<S>(s: S&) -> Outcome {
    let result = recover_locked(s);
    return release(s, result);
}

// Read a pinned rollback snapshot under SHARED. A RESERVED writer cannot
// spill or commit while this connection owns the shared range.
fn read_snapshot<S>(s: S&, out: u8[>..]&) -> Io {
    var rc = s.step(Step.Shared, 0, "");
    if rc == Io.Ok { rc = s.step(Step.Inspect, 0, ""); }
    if rc == Io.Ok || rc == Io.ActiveWriter { rc = s.read_base(out); }
    if s.step(Step.Release, 0, "") != Io.Ok { rc = Io.Error; }
    if rc != Io.Ok { out.clear(); }
    return rc;
}
