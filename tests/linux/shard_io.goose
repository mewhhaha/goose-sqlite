// Disposable test driver with controllable interruption points.
import sqlite.linux_store;
import os;
import binary;
import std;

struct Fixture {
    files: pager_linux::Files = pager_linux::Files {},
    stop: i64 = 0,
    events: i64 = 0,
}

fn read_base(s: Fixture&, out: u8[>..]&) -> sqlite::Io {
    return pager_linux::read_base(s.files, out);
}

fn read_journal(s: Fixture&, out: u8[>..]&) -> sqlite::Io {
    return pager_linux::read_journal(s.files, out);
}

fn step(s: Fixture&, op: sqlite::Step, offset: i64, bytes: const u8[:]) -> sqlite::Io {
    let rc = pager_linux::step(s.files, op, offset, bytes);
    s.events += 1;
    if s.stop == s.events && rc == sqlite::Io.Ok {
        write_stdout("pause\n");
        flush_stdout();
        var answer: u8[>..] = [];
        if !read_line(answer) { abort("parent closed"); }
    }
    return rc;
}

fn main() {
    var argv = args();
    if argv.len != 4 || argv[1] != "disposable"
        || (argv[2] != "put" && argv[2] != "recover" && argv[2] != "batch" && argv[2] != "late") { exit(2); return; }
    let stop, ok = parse_int(argv[3]);
    if !ok { exit(2); return; }
    var nonce: u8[4] = [0; 4];
    if !random_bytes(nonce[..]) { exit(3); return; }
    var s = Fixture { stop: stop, .. };
    if !pager_linux::open_files(s.files) { exit(4); return; }
    let op = sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: "k" },
        value: "candidate", encoding: "text", .. };
    let ops = [op];
    let z = sqlite::Key { worker: "w", binding: "b", key: "z" };
    let a = sqlite::Key { worker: "w", binding: "b", key: "a" };
    var large: u8[12289] = [0; 12289];
    let last = if argv[2] == "late" { large[..] } else { "final" };
    let group = [
        sqlite::Mutation { identity: z, value: "first", encoding: "text", .. },
        sqlite::Mutation { identity: a, value: "second", encoding: "text", .. },
        sqlite::Mutation { identity: z, value: "", encoding: "json", deleted: true },
        op,
        sqlite::Mutation { identity: a, value: last, encoding: "text", .. },
    ];
    let batch = if argv[2] == "put" {
        sqlite::Batch { ops: ops[..], floor: 0, exact: true, .. }
    } else { sqlite::Batch { ops: group[..], floor: 7, .. } };
    var committed = -1;
    let rc = if argv[2] == "recover" { sqlite::recover(s) }
        else { sqlite::commit_batch(s, batch, binary::u32be(nonce[..], 0), committed) };
    if (rc == sqlite::Outcome.Committed) != (committed > 0) { abort("floor outcome"); }
    if rc == sqlite::Outcome.Committed { write_stdout("committed\n"); }
    else if rc == sqlite::Outcome.Recovered { write_stdout("recovered\n"); }
    else if rc == sqlite::Outcome.Uncertain { exit(5); }
    else if rc == sqlite::Outcome.Busy { exit(7); }
    else if rc == sqlite::Outcome.Rejected { exit(8); }
    else if rc == sqlite::Outcome.RecoveryRequired { exit(9); }
    else { exit(6); }
}
