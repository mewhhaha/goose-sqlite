// A history insert and the matching pointer are one DD transaction.
// Validate their relationship before either dirty page can enter a frame.
namespace sqlite;
import sqlite.leaf;
import sqlite.wal_append;
import std;

struct Deployment {
    history: const u8[:],
    active: const u8[:],
}

// Both LEFT JOINs use BINARY comparison. An active pointer with no matching
// (worker, deployment) projects NULLs, including when the ID alone matches.
fn deployment_join(db: Database, row: const Row&, other: Row&, detail: bool) -> i64 {
    let root = if detail { 4 } else { 2 };
    var cur = Cursor { db: db, .. };
    if start(cur,root).len != 0 { return -1; }
    loop {
        let more,err = next(cur,other);
        if err.len != 0 { return -1; }
        if !more { return 0; }
        if !control_record(root,other.values[..]) { return -1; }
        if bytes(row,row.values[0]) == bytes(other,other.values[1])
            && bytes(row,row.values[1]) == bytes(other,other.values[0]) { return 1; }
    }
}

// Evaluate the predicate under WRITE against the same view that supplies
// the delete keys. A deployment with the same worker but a different ID
// can never qualify its replacement. Keep history and its overflow intact.
fn withdraw_active(tx: ChangeSet&, worker: const u8[:], sweep: bool, now: i64) -> i64 {
    let db = tx.db;
    if !control_layout(db) { return -1; }
    var cur = Cursor { db: db, .. };
    if start(cur,4).len != 0 { return -1; }
    var active = Row {};
    var history = Row {};
    var removals = Revisions {};
    loop {
        let more,err = next(cur,active);
        if err.len != 0 { return -1; }
        if !more { break; }
        if !control_record(4,active.values[..]) { return -1; }
        if sweep {
            let match_count = deployment_join(db,active,history,false);
            if match_count < 0 { return -1; }
            if match_count == 0 || history.values[8].integer != 1
                || history.values[9].kind == Kind.Null || history.values[9].integer > now { continue; }
        } else if bytes(active,active.values[0]) != worker { continue; }
        if !append_change(removals,active.payload[..],Action.Remove) { return -1; }
    }
    if removals.entries.len == 0 { return 0; }
    if stage_rows(tx,4,removals,0).len != 0 || !control_layout(local_view(tx)) { return -1; }
    bump_generation(tx);
    tx.ready = true;
    return removals.entries.len;
}

fn encode_frames(op: Deployment, image: const u8[:], prefix: WalSeed,
                 out: u8[>..]&) -> const u8[:] {
    let db, err = parse_header(image,true);
    if err.len != 0 || !control_layout(db) { return "invalid deployment catalog"; }
    var tx = ChangeSet { db: db, .. };
    var a = Row {};
    a.payload.append(op.active);
    var active = Revisions {};
    if decode(a).len != 0 || !control_record(4,a.values[..]) || !append_change(active,op.active,Action.Upsert) {
        return "invalid active pointer";
    }
    if op.history.len == 0 {
        var history = Row {};
        if deployment_join(db,a,history,false) != 1 { return "deployment not retained"; }
    } else {
        var d = Row {};
        d.payload.append(op.history);
        if decode(d).len != 0 || !control_record(2,d.values[..])
            || bytes(d,d.values[0]) != bytes(a,a.values[1]) || bytes(d,d.values[1]) != bytes(a,a.values[0])
            || d.values[7].integer != a.values[2].integer { return "unmatched deployment pointer"; }
        var history = Revisions {};
        if !append_change(history,op.history,Action.Insert,MAX_HISTORY_RECORD) { return "history record limit"; }
        let issue = stage_rows(tx,2,history,0);
        if issue.len != 0 { return issue; }
    }
    let why = stage_rows(tx,4,active,0);
    if why.len != 0 { return why; }
    // Validate the prospective view before publishing any frame. The
    // base extent and header remain unchanged until the final commit.
    if !control_layout(local_view(tx)) { return "invalid prospective catalog"; }
    bump_generation(tx);
    tx.ready = true;
    return append_frames(tx,prefix,out);
}
