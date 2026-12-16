// Single-region WAL append. Assumes a durable existing WAL pathname, Linux
// x64 and powersafe overwrite as on the default SQLite unix VFS.
namespace pager_linux;
import sqlite.live_wal;
import sqlite.wal_append;
import sqlite.transaction;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;

const WAL_WRITE: i64 = 120;

fn native32(buf: u8[:], offset: i64, value: i64) {
    for j in 4 { buf[offset+j] = (value >> (8*j)) as! u8; }
}

fn next_header(old: const u8[:], frames: const u8[:], header: u8[:]) {
    copy_from(header, old);
    let last = frames[frames.len-sqlite::FRAME_SIZE..];
    let change: i64 = binary::u32le(old, 8);
    native32(header, 8, change+1);
    native32(header, 16, binary::u32le(old,16) + frames.len/sqlite::FRAME_SIZE);
    native32(header, 20, binary::u32be(last,4));
    native32(header, 24, binary::u32be(last,16));
    native32(header, 28, binary::u32be(last,20));
    var sum = sqlite::WalSum { big: false, .. };
    sqlite::accumulate(sum, header[..40]);
    native32(header, 40, sum.a);
    native32(header, 44, sum.b);
}

// Canonical index for a clean generation. Requiring unused slots to be zero
// refuses rollback debris, interrupted publication and stale tail entries.
fn index_entry(buf: u8[:], frame: i64, page: i64) -> i64 {
    native32(buf,136+4*(frame-1),page);
    var slot = (page*383) % 8192;
    for probe in frame {
        let pos = 16384+2*slot;
        if binary::u16le(buf,pos) == 0 {
            buf[pos] = frame as! u8;
            buf[pos+1] = (frame >> 8) as! u8;
            return pos;
        }
        slot = (slot+1) % 8192;
    }
    return -1;
}

fn clean_index(r: const WalReader&, log: const u8[:], buf: u8[:]) -> bool {
    let count: i64 = binary::u32le(r.header[..],16);
    if count < 1 || count > sqlite::FIRST_REGION_FRAMES { return false; }
    for i in count {
        let page = binary::u32be(log,32+i*sqlite::FRAME_SIZE);
        if index_entry(buf,i+1,page) < 0 { return false; }
    }
    for i in 34..8192 {
        if linux::load_acquire(r.region,i*4) != binary::u32le(buf,i*4) { return false; }
    }
    return true;
}

fn publish_word(r: const WalReader&, offset: i64, word: u32) -> bool {
    return linux::store_release(r.region,offset,word) == 0
        && linux::load_acquire(r.region,offset) == word;
}

// Only the exclusive writer changes the directory or hash. One naturally
// aligned x64 release store replaces an empty u16 and preserves the adjacent
// u16 exactly. Stock readers can only observe an old or new complete lane.
fn publish_entry(r: const WalReader&, buf: u8[:], frame: i64, page: u32) -> bool {
    let pos = index_entry(buf,frame,page);
    if pos < 0 { return false; }
    let aligned = pos - pos%4;
    let word = binary::u32le(buf,aligned);
    let before: i64 = word;
    if linux::load_acquire(r.region,aligned) != before - (frame << ((pos-aligned)*8)) { return false; }
    return publish_word(r,136+4*(frame-1),page) && publish_word(r,aligned,word);
}

fn publish_header<S>(r: const WalReader&, header: const u8[:], offset: i64, observer: S&) -> bool {
    for i in 12 {
        if !publish_word(r,offset+i*4,binary::u32le(header,4*i)) { return false; }
        if i == 5 { observer.phase("half",offset); }
    }
    linux::shared_barrier();
    observer.phase("copy",offset);
    return true;
}

fn append_locked<S>(r: const WalReader&, expected: i64, op: sqlite::Mutation,
                    observer: S&) -> sqlite::Outcome {
    let mx: i64 = binary::u32le(r.header[..],16);
    if !confirm_slot(r) { return sqlite::Outcome.Busy; }
    let backfill = linux::load_acquire(r.region,96);
    if mx == 0 || mx >= sqlite::FIRST_REGION_FRAMES || backfill < 0 || backfill >= mx
        || linux::load_acquire(r.region,128) < backfill {
        return sqlite::Outcome.Rejected;
    }
    if !exact_length(r,mx) { return sqlite::Outcome.RecoveryRequired; }
    var image: u8[>..] = [];
    var prefix: u8[>..] = [];
    var frames: u8[>..] = [];
    var buf: u8[>..] = [];
    buf.resize(SHM_SIZE,0);
    if !read_pinned(r,image,prefix,true) || !clean_index(r,prefix[..],buf[..]) {
        return sqlite::Outcome.RecoveryRequired;
    }
    if sqlite::kv_frames(image[..],prefix[..],expected,op,frames).len != 0 {
        return sqlite::Outcome.Rejected;
    }
    return publish_frames(r,mx,prefix.len,frames[..],buf[..],observer);
}

fn publish_frames<S>(r: const WalReader&, mx: i64, start: i64, frames: const u8[:],
                     buf: u8[:], observer: S&) -> sqlite::Outcome {
    var header: u8[48] = [0; 48];
    next_header(r.header[..],frames[..],header[..]);
    let count = frames.len/sqlite::FRAME_SIZE;
    observer.phase("locked",0);
    for i in count {
        let offset = i*sqlite::FRAME_SIZE;
        let frame = frames[offset..offset+sqlite::FRAME_SIZE];
        let h, rc = linux::write_at(r.log,start+offset,frame[..24]);
        if h != 24 || rc != 0 { return sqlite::Outcome.Uncertain; }
        observer.phase("header",i);
        let n, issue = linux::write_at(r.log,start+offset+24,frame[24..]);
        if n != 4096 || issue != 0 { return sqlite::Outcome.Uncertain; }
        observer.phase("frame",i);
    }
    if linux::sync(r.log) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("synced",0);
    for i in count {
        if !publish_entry(r,buf[..],mx+i+1,binary::u32be(frames[..],i*sqlite::FRAME_SIZE)) {
            return sqlite::Outcome.Uncertain;
        }
        observer.phase("entry",i);
    }
    if !publish_header(r,header[..],48,observer) || !publish_header(r,header[..],0,observer) {
        return sqlite::Outcome.Uncertain;
    }
    var check: u8[48] = [0; 48];
    if !index_header(r.region,check[..]) || check[..] != header[..] { return sqlite::Outcome.Uncertain; }
    return sqlite::Outcome.Committed;
}

fn append_wal<S>(dir: const linux::Directory&, name: const u8[:], expected: i64,
                 op: sqlite::Mutation, observer: S&) -> sqlite::Outcome {
    var r = WalReader {};
    let pin = begin_read(r,dir,name,true,true);
    if pin == Pin.Busy { return sqlite::Outcome.Busy; }
    if pin != Pin.Pinned { return sqlite::Outcome.Rejected; }
    var result = sqlite::Outcome.Rejected;
    var ok = true;
    if r.slot > 0 {
        observer.phase("pinned",0);
        let lock = linux::lock_exclusive(r.shm,WAL_WRITE,1);
        if lock == 0 {
            let ckpt = linux::lock_shared(r.shm,WAL_CKPT,1);
            if ckpt == 0 {
                result = append_locked(r,expected,op,observer);
                if linux::unlock(r.shm,WAL_CKPT,1) != 0 { ok = false; }
            } else { result = if linux::lock_busy(ckpt) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed }; }
            if linux::unlock(r.shm,WAL_WRITE,1) != 0 { ok = false; }
            observer.phase("unlocked",0);
        } else { result = if linux::lock_busy(lock) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed }; }
    }
    if !end_read(r) || !ok { return sqlite::Outcome.Uncertain; }
    observer.phase("released",0);
    return result;
}

fn exact_length(r: const WalReader&, mx: i64) -> bool {
    var info = linux::FileStat {};
    return linux::stat(r.shm,info) == 0 && info.size == SHM_SIZE
        && linux::stat(r.log,info) == 0 && info.size == 32+mx*sqlite::FRAME_SIZE;
}
