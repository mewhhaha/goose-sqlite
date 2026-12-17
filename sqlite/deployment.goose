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

fn retained(db: Database, active: const Row&) -> bool {
    var cur = Cursor { db: db, .. };
    var d = Row {};
    if start(cur,2).len != 0 { return false; }
    loop {
        let more,err = next(cur,d);
        if err.len != 0 || !more || !control_record(2,d.values[..]) { return false; }
        if bytes(d,d.values[0]) == bytes(active,active.values[1]) {
            return bytes(d,d.values[1]) == bytes(active,active.values[0]);
        }
    }
}

fn encode_frames(op: Deployment, image: const u8[:], prefix: const u8[:],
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
        if !retained(db,a) { return "deployment not retained"; }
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
