import sqlite.live_reset;
import sqlite.live_passive;
import sqlite.live_checkpoint;
import sqlite.live_recover;
import sqlite.live_write;
import linux.file;
import sqlite.wal_append;
import std;
import os;

fn encode(batch: sqlite::Batch) {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var suffix: u8[>..] = [];
    var end = sqlite::WalBoundary {};
    if !read_file("database.copy", base) || !read_file("wal.copy", log)
        || sqlite::wal_snapshot(base[..], log[..], image, end).len != 0
        || sqlite::encode_frames(batch, image[..], sqlite::verified_seed(log[..]), suffix).len != 0 { exit(3); }
    write_stdout(suffix[..]);
}

fn main() {
    var argv = args();
    let op = sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: "73" },
                                value: "a\0b", encoding: "binary", .. };
    if argv.len == 4 && argv[1] == "reset" { reset(argv[2],argv[3]); return; }
    if argv.len == 4 && argv[1] == "passive" { passive(argv[2],argv[3]); return; }
    if argv.len == 4 && (argv[1] == "recover" || argv[1] == "checkpoint") { recover(argv[2],argv[3],argv[1] == "checkpoint"); return; }
    if argv.len == 2 && argv[1] == "layout" { layout(); return; }
    if argv.len == 2 && argv[1] == "scan" { scan(); return; }
    if argv.len == 2 && argv[1] == "encode" {
        let ops = [op];
        encode(sqlite::Batch { ops: ops[..], floor: 4, exact: true, .. });
        return;
    }
    if argv.len == 4 && argv[1] == "positions" {
        let a, ok = parse_int(argv[2]);
        let b, valid = parse_int(argv[3]);
        if !ok || !valid { exit(2); }
        let positions = [a,b];
        let ops = [op,sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: "k" },
                                         value: "", encoding: "json", deleted: true }];
        encode(sqlite::Batch { ops: ops[..], floor: 7, positions: positions[..], .. });
        return;
    }
    if argv.len == 5 && argv[1] == "disposable-put" {
        var payload: u8[>..] = [];
        while payload.len <= 4096 && read_stdin(payload,4097) {}
        let put = sqlite::Mutation { identity: sqlite::Key { worker: "w", binding: "b", key: argv[4] },
                                     value: payload[..], encoding: "binary", .. };
        live(argv[2],argv[3],"-",put);
        return;
    }
    if argv.len == 5 && argv[1] == "disposable" { live(argv[2],argv[3],argv[4],op); return; }
    exit(2);
}

struct Pause { stop: const u8[:] }

fn phase(p: Pause&, label: const u8[:], n: i64) {
    if p.stop == "-" { return; }
    var point: u8[>..] = [];
    format(point,label,n);
    if point[..] == p.stop {
        write_stderr("pause\n");
        var answer: u8[>..] = [];
        if !read_line(answer) || answer[..] != "resume" { abort("parent closed"); }
    }
}

fn live(name: const u8[:], floor: const u8[:], stop: const u8[:], op: sqlite::Mutation) {
    let expected, ok = parse_int(floor);
    var dir = linux::Directory {};
    if !ok || linux::directory(".",dir) != 0 { exit(2); }
    var observer = Pause { stop: stop };
    let result = pager_linux::append_wal(dir,name,expected,op,observer);
    if linux::close(dir) != 0 { exit(5); }
    if result == sqlite::Outcome.Committed { write_stdout("committed\n"); return; }
    if result == sqlite::Outcome.Rejected { exit(3); }
    if result == sqlite::Outcome.Uncertain { exit(5); }
    if result == sqlite::Outcome.Busy { exit(7); }
    if result == sqlite::Outcome.RecoveryRequired { exit(9); }
    exit(6);
}

fn scan() {
    var base: u8[>..] = [];
    var log: u8[>..] = [];
    var image: u8[>..] = [];
    var region: u8[>..] = [];
    if !read_file("database.copy",base) || !read_file("wal.copy",log)
        || sqlite::recover_index(base[..],log[..],image,region).len != 0 { exit(3); }
    write_stdout(region[..]);
    write_stdout(image[..]);
}

fn recover(name: const u8[:], stop: const u8[:], backfill: bool) {
    var dir = linux::Directory {};
    if linux::directory(".",dir) != 0 { exit(2); }
    var observer = Pause { stop: stop };
    var r = pager_linux::WalReader {};
    let result = pager_linux::recover_live(r,dir,name,observer,backfill);
    var checkpoint = pager_linux::Checkpoint.Refused;
    if result == sqlite::Outcome.Recovered && backfill {
        checkpoint = pager_linux::checkpoint(r,observer);
        if checkpoint == pager_linux::Checkpoint.Complete { phase(observer,"backfilled",0); }
    }
    if result == sqlite::Outcome.Recovered && !pager_linux::end_read(r) { exit(6); }
    if linux::close(dir) != 0 { exit(6); }
    if result == sqlite::Outcome.Recovered && backfill {
        if checkpoint == pager_linux::Checkpoint.Complete { write_stdout("checkpointed\n"); return; }
        if checkpoint == pager_linux::Checkpoint.Busy { exit(7); }
        if checkpoint == pager_linux::Checkpoint.Refused { exit(3); }
        exit(6);
    }
    if result == sqlite::Outcome.Recovered { write_stdout("recovered\n"); return; }
    if result == sqlite::Outcome.Rejected { exit(3); }
    if result == sqlite::Outcome.Busy { exit(7); }
    exit(6);
}

fn passive(name: const u8[:], stop: const u8[:]) {
    var dir = linux::Directory {};
    if linux::directory(".",dir) != 0 { exit(2); }
    var observer = Pause { stop: stop };
    var report = pager_linux::Progress {};
    let result = pager_linux::passive(dir,name,report,observer);
    if linux::close(dir) != 0 { exit(6); }
    if result == pager_linux::Checkpoint.Busy { write_stdout("1 -1 -1\n"); return; }
    if result == pager_linux::Checkpoint.Refused { exit(3); }
    if result != pager_linux::Checkpoint.Complete { exit(6); }
    var out: u8[>..] = [];
    format(out,"0 ",report.frames," ",report.backfilled,"\n");
    write_stdout(out[..]);
}

fn reset(name: const u8[:], stop: const u8[:]) {
    var dir = linux::Directory {};
    if linux::directory(".",dir) != 0 { exit(2); }
    var observer = Pause { stop: stop };
    let result = pager_linux::reset_backfilled(dir,name,observer);
    if linux::close(dir) != 0 { exit(5); }
    if result == sqlite::Outcome.Committed { write_stdout("reset\n"); return; }
    if result == sqlite::Outcome.Rejected { exit(3); }
    if result == sqlite::Outcome.Busy { exit(7); }
    if result == sqlite::Outcome.Uncertain { exit(5); }
    exit(6);
}

fn layout() {
    var log: u8[>..] = [];
    var buf: u8[>..] = [];
    var end = sqlite::WalBoundary {};
    if !read_file("wal.copy",log) || sqlite::scan_wal(log[..],end).len != 0
        || end.width != 4096 || end.frames == 0 || end.tail != 0 { exit(3); }
    buf.resize(sqlite::index_bytes(end.frames),0);
    if !sqlite::build_lookup(log[..],end.frames,buf[..]) { exit(3); }
    write_stdout(buf[sqlite::DIRECTORY_START..]);
}
