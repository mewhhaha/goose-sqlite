// Bounded multi-region WAL append. Assumes a durable existing WAL pathname, Linux
// x64 and powersafe overwrite as on the default SQLite unix VFS.
namespace pager_linux;
import sqlite.live_wal;
import sqlite.window;
import sqlite.wal_index;
import sqlite.transaction;
import linux.file;
import linux.lock;
import linux.shared;
import binary;
import std;
import os;

// WRITE excludes every other index publisher. Compare the complete
// lookup area, including unused slots. The ordered copies are NOT atomic:
// overwrite only while unreachable (invalid headers in recovery, excluded
// WAL readers at mxFrame=0, or whole regions beyond the published end).
// Live entries and headers still require publish_word. PASSIVE may race
// a writer and must keep its independent atomic prefix checks.
var lookup_buf: u8[SHM_SIZE] = [0;SHM_SIZE];

fn check_lookup_reader<R>(r: const WalReader&, offset: i64, expected: const u8[:], install: bool, reader: R&) -> bool {
    if offset < sqlite::DIRECTORY_START || offset > sqlite::LIVE_INDEX_LIMIT
        || expected.len == 0 || expected.len > sqlite::LIVE_INDEX_LIMIT-offset { return false; }
    var pos = 0;
    while pos < expected.len {
        let n = min(expected.len-pos,SHM_SIZE);
        let chunk = expected[pos..pos+n];
        if install && linux::write_region(r.region,offset+pos,chunk) != 0 { return false; }
        if linux::read_region(r.region,offset+pos,lookup_buf[..n]) != 0
            || !reader.equal_bytes(lookup_buf[..n],chunk) { return false; }
        pos += n;
    }
    return true;
}

fn check_lookup(r: const WalReader&, offset: i64, expected: const u8[:], install: bool) -> bool {
    var reader = ByteChecksum {};
    return check_lookup_reader(r,offset,expected,install,reader);
}

fn copy_lookup(r: const WalReader&, region: const u8[:], start: i64, stop: i64) -> bool {
    return start >= sqlite::DIRECTORY_START && stop <= region.len && start < stop
        && check_lookup(r,start,region[start..stop],true);
}

fn lookup_matches_reader<R>(r: const WalReader&, buf: const u8[:], reader: R&) -> bool {
    return buf.len >= SHM_SIZE && buf.len%SHM_SIZE == 0
        && check_lookup_reader(r,sqlite::DIRECTORY_START,buf[sqlite::DIRECTORY_START..],false,reader);
}

fn lookup_matches(r: const WalReader&, buf: const u8[:]) -> bool {
    var reader = ByteChecksum {};
    return lookup_matches_reader(r,buf,reader);
}

fn publish_word(r: const WalReader&, offset: i64, word: u32) -> bool {
    return linux::store_release(r.region,offset,word) == 0
        && linux::load_acquire(r.region,offset) == word;
}

// Only the exclusive writer changes the directory or hash. One naturally
// aligned x64 release store replaces an empty u16 and preserves the adjacent
// u16 exactly. Stock readers can only observe an old or new complete lane.
fn publish_entry(r: const WalReader&, buf: u8[:], frame: i64, page: u32) -> bool {
    let addr = sqlite::frame_address(frame);
    let off = addr.region*SHM_SIZE;
    if off+SHM_SIZE > buf.len { return false; }
    let pos = sqlite::index_entry(buf[off..off+SHM_SIZE],addr,page);
    if pos < 0 { return false; }
    let aligned = off + pos - pos%4;
    let word = binary::u32le(buf,aligned);
    let before: i64 = word;
    if linux::load_acquire(r.region,aligned) != before - (addr.local_frame << ((pos%4)*8)) { return false; }
    return publish_word(r,off+addr.page_offset,page) && publish_word(r,aligned,word);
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

fn append_locked<S,B>(r: WalReader&, dir: const linux::Directory&, batch: const B&,
                    observer: S&) -> sqlite::Outcome {
    let mx: i64 = binary::u32le(r.header[..],16);
    if !confirm_slot(r) { return sqlite::Outcome.Busy; }
    if mx == 0 { return begin_generation(r,dir,batch,observer); }
    let backfill = linux::load_acquire(r.region,96);
    if mx > sqlite::LIVE_FRAMES || backfill < 0 || backfill > mx
        || linux::load_acquire(r.region,128) < backfill {
        return sqlite::Outcome.Rejected;
    }
    if append_extent(r,mx) < 0 { return sqlite::Outcome.RecoveryRequired; }
    var image: u8[>..] = [];
    var w = Window { db: r.db, wal: r.log, .. };
    if r.slot <= 0 || !r.pinned || !scan_window(w,mx,r.header[..])
        || !compact_image(w,r.allow_blank,image) { return sqlite::Outcome.RecoveryRequired; }
    var seed = sqlite::WalSeed { frames: mx, pages: w.pages, .. };
    seed.salts[..].move_from(w.head[16..24]);
    seed.sum = sqlite::WalSum { a: w.a as u32, b: w.b as u32, big: (w.head[3]&1) != 0 };
    var frames: u8[>..] = [];
    if batch.encode_frames(image[..],seed,frames).len != 0 { return sqlite::Outcome.Rejected; }
    return publish_suffix(r,mx,frames[..],w.region,observer);
}

fn restart_header(region: u8[:]) -> bool {
    let salt: i64 = binary::u32be(region,32);
    sqlite::put32(region,32,salt+1);
    if !random_bytes(region[36..40]) { return false; }
    sqlite::native32(region,16,0);
    sqlite::seal_header(region[..48]);
    region[48..96].move_from(region[..48]);
    // Reader 1 is available at end zero, the others are unused. The
    // prior hash entries have no visible frames and are cleared on reuse.
    sqlite::native32(region,96,0);
    sqlite::native32(region,104,0);
    for off in [108,112,116] { sqlite::native32(region,off,0xffffffff); }
    sqlite::native32(region,128,0);
    return true;
}

// Keep the copies unequal until all counters are safe for mxFrame=0.
// A surviving stock reader that encounters a torn pair will serialize
// recovery on WRITE. Slot-zero readers need only the already synced base.
fn publish_restart<S>(r: WalReader&, region: const u8[:], observer: S&) -> bool {
    if !publish_header(r,region[..48],48,observer) { return false; }
    for offset in [96,104,108,112,116,128] {
        if !publish_word(r,offset,binary::u32le(region,offset)) { return false; }
    }
    linux::shared_barrier();
    observer.phase("counters",0);
    return publish_header(r,region[..48],0,observer) && index_header(r.region,r.header[..])
        && r.header[..] == region[..48] && consistent(r,0);
}

// The DD writer already owns WRITE, shared CKPT and a nonzero mark.
// Upgrade all four WAL bytes in one OFD operation. A conflicting reader
// leaves the original shared mark intact and forces an ordinary append.
fn try_restart<S>(r: WalReader&, mx: i64, frames: u8[:], observer: S&) -> sqlite::Outcome {
    let physical = append_extent(r,mx);
    var w = Window { db: r.db, wal: r.log, .. };
    if physical < 0 || !scan_window(w,mx,r.header[..]) || w.size != w.pages*4096
        || !verify_base(w,mx) { return sqlite::Outcome.Rejected; }
    if !map_index(r,w.region.len,false,observer) { return sqlite::Outcome.Failed; }
    if !lookup_matches(r,w.region[..]) || !confirm_slot(r)
        || linux::load_acquire(r.region,128) != mx { return sqlite::Outcome.Rejected; }
    if binary::u32be(w.head[..],12) == 0xffffffff { return sqlite::Outcome.Rejected; }
    let readers = linux::lock_exclusive(r.shm,WAL_READ+1,4);
    if readers != 0 { return if linux::lock_busy(readers) { sqlite::Outcome.Busy } else { sqlite::Outcome.Failed }; }
    let ok = confirm_slot(r) && linux::load_acquire(r.region,96) == w.mx
        && linux::sync(r.log) == 0 && linux::sync(r.db) == 0;
    w.region[..48].move_from(r.header[..]);
    let reset = ok && restart_header(w.region[..]) && publish_restart(r,w.region[..],observer)
        && clear_generation(r,observer);
    // Once mxFrame=0 is published, WRITE and CKPT alone suffice.
    // Release all reader bytes before the next nonzero publication.
    if linux::unlock(r.shm,WAL_READ+1,4) != 0 { return sqlite::Outcome.Uncertain; }
    r.slot = -1;
    r.pinned = false;
    if !reset { return sqlite::Outcome.Uncertain; }
    observer.phase("restart",0);
    return recycle_locked(r,w,physical,frames,observer);
}

// The prepared transaction was encoded at the prior end. Its page
// numbers, commit size and data stay unchanged. Rebase only frame salts
// and rolling checksums. Sync the old base before retiring any log byte.
fn recycle_locked<S>(r: WalReader&, w: Window&, physical: i64, frames: u8[:], observer: S&) -> sqlite::Outcome {
    let seq: i64 = binary::u32be(w.head[..],12);
    var head: u8[32] = [0;32];
    sqlite::generation_header(head[..],w.region[32..40],seq+1);
    var sum = sqlite::WalSum { a: binary::u32be(head[..],24), b: binary::u32be(head[..],28), big: false };
    for i in (frames.len/sqlite::FRAME_SIZE) {
        let frame = frames[i*sqlite::FRAME_SIZE..(i+1)*sqlite::FRAME_SIZE];
        frame[8..16].move_from(head[16..24]);
        sqlite::accumulate(sum,frame[..8]);
        sqlite::accumulate(sum,frame[24..]);
        sqlite::put32(frame,16,sum.a);
        sqlite::put32(frame,20,sum.b);
    }
    if !write_header(r,head[..],observer) { return sqlite::Outcome.Uncertain; }
    var fresh: u8[>..] = [];
    fresh.resize(SHM_SIZE,0);
    return publish_frames(r,0,32,frames,fresh[..],observer,physical);
}

fn publish_suffix<S>(r: WalReader&, mx: i64, frames: u8[:], buf: u8[>..]&, observer: S&, coalesce: bool = false) -> sqlite::Outcome {
    var reader = ByteChecksum {};
    return publish_suffix_reader(r,mx,frames,buf,observer,reader,coalesce);
}

fn publish_suffix_reader<S,R>(r: WalReader&, mx: i64, frames: u8[:], buf: u8[>..]&, observer: S&, reader: R&, coalesce: bool = false, known_physical: i64 = -1) -> sqlite::Outcome {
    if linux::load_acquire(r.region,96) == mx {
        if !r.may_backfill || r.slot <= 0 || frames.len > sqlite::FIRST_REGION_FRAMES*sqlite::FRAME_SIZE {
            return sqlite::Outcome.Rejected;
        }
        let status = try_restart(r,mx,frames,observer);
        if status != sqlite::Outcome.Busy { return status; }
    }
    let last = mx + frames.len/sqlite::FRAME_SIZE;
    if last > sqlite::LIVE_FRAMES { return sqlite::Outcome.Rejected; }
    let active = sqlite::index_bytes(mx);
    buf.resize(sqlite::index_bytes(last),0);
    if !map_index(r,buf.len,true,observer) { return sqlite::Outcome.Failed; }
    if (known_physical < 0 && !confirm_slot(r)) || !lookup_matches_reader(r,buf[..active],reader) {
        return sqlite::Outcome.RecoveryRequired;
    }
    // Old index capacity survives TRUNCATE. Only clear newly entered
    // regions. No pinned reader can address a frame beyond mx.
    if active < buf.len {
        if !clear_words_reader(r,active,buf.len,reader) { return sqlite::Outcome.Failed; }
        linux::shared_barrier();
        observer.phase("cleared",0);
    }
    let end = 32+mx*sqlite::FRAME_SIZE;
    let physical = if known_physical >= 0 { known_physical } else { append_extent(r,mx) };
    if physical < end { return sqlite::Outcome.RecoveryRequired; }
    if physical > end {
        // A partial overwrite must never turn stale payload into a
        // complete, bad-checksum frame bearing this generation's salts.
        if linux::truncate(r.log,end) != 0 || linux::sync(r.log) != 0 { return sqlite::Outcome.Failed; }
        observer.phase("retired",0);
    }
    observer.phase("locked",0);
    return publish_frames(r,mx,end,frames,buf[..],observer,0,coalesce);
}

fn publish_frames<S>(r: const WalReader&, mx: i64, start: i64, frames: const u8[:],
                     buf: u8[:], observer: S&, reuse: i64 = 0, coalesce: bool = false) -> sqlite::Outcome {
    var header: u8[48] = [0; 48];
    sqlite::next_header(r.header[..],frames[..],header[..]);
    let count = frames.len/sqlite::FRAME_SIZE;
    if coalesce && start >= reuse && frames.len > 0 {
        let n, rc = linux::write_at(r.log,start,frames);
        if n != frames.len || rc != 0 { return sqlite::Outcome.Uncertain; }
    } else {
        for i in count {
            let offset = i*sqlite::FRAME_SIZE;
            let frame = frames[offset..offset+sqlite::FRAME_SIZE];
            // In a reused sector the old salt remains invalid while its
            // payload changes. Never expose an old payload under new salts
            // at a syscall boundary. New EOF frames use header-first order.
            if start+offset < reuse {
                let bytes,err = linux::write_at(r.log,start+offset+24,frame[24..]);
                if bytes != 4096 || err != 0 { return sqlite::Outcome.Uncertain; }
                observer.phase("payload",i);
            }
            let h, rc = linux::write_at(r.log,start+offset,frame[..24]);
            if h != 24 || rc != 0 { return sqlite::Outcome.Uncertain; }
            observer.phase("header",i);
            if start+offset >= reuse {
                let n, issue = linux::write_at(r.log,start+offset+24,frame[24..]);
                if n != 4096 || issue != 0 { return sqlite::Outcome.Uncertain; }
            }
            observer.phase("frame",i);
        }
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
    if (r.slot > 0 || binary::u32le(r.header[..],16) == 0) && journal_absent(dir,name) {
        observer.phase("pinned",0);
        let lock = linux::lock_exclusive(r.shm,WAL_WRITE,1);
        if lock == 0 {
            let ckpt = linux::lock_shared(r.shm,WAL_CKPT,1);
            if ckpt == 0 {
                let ops = [op];
                let batch = sqlite::Batch { ops: ops[..], floor: expected, exact: true, .. };
                result = append_locked(r,dir,batch,observer);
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

// Only WRITE or exclusive first-owner recovery may extend. Allocate each
// new 4 KiB page before mapping it so a failed allocation is an I/O error.
// A kill leaves a page-aligned, reusable extent. Keep every existing byte
// and all kernel locks. Only this handle's own mapping is ever replaced.
fn map_index<S>(r: WalReader&, size: i64, grow: bool, observer: S&) -> bool {
    if size < SHM_SIZE || size > sqlite::LIVE_INDEX_LIMIT || size%SHM_SIZE != 0 { return false; }
    var info = linux::FileStat {};
    if linux::stat(r.shm,info) != 0 || info.size < 0 || info.size > sqlite::LIVE_INDEX_LIMIT
        || info.size%4096 != 0 || (!grow && info.size < size) { return false; }
    var pos = info.size;
    while pos < size {
        let n,rc = linux::write_at(r.shm,pos+4095,"\0");
        if n != 1 || rc != 0 { return false; }
        pos += 4096;
        observer.phase("grow",pos/4096);
    }
    if r.region.token != 0 {
        if size == SHM_SIZE { return true; }
        if linux::unmap(r.region) != 0 { return false; }
    }
    if linux::map_shared(r.shm,0,size,true,r.region) != 0 { return false; }
    observer.phase("mapped",size/SHM_SIZE);
    return true;
}

// Stock RESTART overwrites the beginning of an existing WAL. Old
// generations may remain after the current commit. Call only with WRITE
// or exclusive recovery. This is an extent hint, never a checksum proof.
// Walk backwards through complete older-salt runs. A partial, conflicting
// or unrecognized suffix keeps its physical length and must fail the
// existing exact-end test. Never skip a current-salt frame.
fn generation_extent(file: const linux::File&, size: i64) -> i64 {
    if size <= 32+sqlite::FRAME_SIZE || size > sqlite::LIVE_WAL_LIMIT
        || (size-32)%sqlite::FRAME_SIZE != 0 { return size; }
    var head: u8[32] = [0;32];
    let n,rc = linux::read_at(file,0,head[..]);
    if rc != 0 || n != head.len { return -1; }
    let salt: i64 = binary::u32be(head[..],16);
    if binary::u32be(head[..],12) == 0 { return size; }
    var prior: i64 = 2147483648;
    var nonce: i64 = 0;
    var pos = size;
    var frame: u8[16] = [0;16];
    while pos > 32 {
        let got,err = linux::read_at(file,pos-sqlite::FRAME_SIZE,frame[..]);
        if err != 0 || got != frame.len { return -1; }
        if frame[8..16] == head[16..24] { return pos; }
        let old: i64 = binary::u32be(frame[..],8);
        let age = (salt-old+4294967296)%4294967296;
        let second: i64 = binary::u32be(frame[..],12);
        let page: i64 = binary::u32be(frame[..],0);
        if age <= 0 || age > prior || age >= 2147483648
            || (age == prior && nonce != second) || !sqlite::live_page(page)
            || (binary::u32be(frame[..],4) != 0 && !sqlite::live_page(binary::u32be(frame[..],4))) { return size; }
        prior = age;
        nonce = second;
        pos -= sqlite::FRAME_SIZE;
    }
    // A process may die just after syncing the new header, before
    // replacing any of the obsolete frames. Require the previous salt.
    return if prior == 1 { 32 } else { size };
}

// Return the physical size so a publisher can retire an old suffix
// after checking the entire current prefix and before the first write.
fn append_extent(r: const WalReader&, mx: i64) -> i64 {
    var info = linux::FileStat {};
    let end = 32+mx*sqlite::FRAME_SIZE;
    if mx < 1 || mx > sqlite::LIVE_FRAMES
        || linux::stat(r.shm,info) != 0 || info.size < sqlite::index_bytes(mx)
        || info.size > sqlite::LIVE_INDEX_LIMIT || info.size%4096 != 0
        || linux::stat(r.log,info) != 0 || info.size < end { return -1; }
    if info.size != end && generation_extent(r.log,info.size) != end { return -1; }
    return info.size;
}

fn exact_length(r: const WalReader&, mx: i64) -> bool {
    return append_extent(r,mx) == 32+mx*sqlite::FRAME_SIZE;
}

// Slot zero protects the base throughout the first transaction. A stock
// TRUNCATE may leave the old directory intact, while a cold stock opener
// leaves an empty index with no page geometry. Require zero physical length
// in either case. A failed first attempt may have left a recoverable commit.
fn empty_extent(r: const WalReader&) -> bool {
    var info = linux::FileStat {};
    return linux::stat(r.shm,info) == 0 && info.size >= SHM_SIZE
        && info.size <= sqlite::LIVE_INDEX_LIMIT && info.size%4096 == 0
        && linux::stat(r.log,info) == 0 && info.size == 0;
}

fn clear_words_reader<R>(r: const WalReader&, start: i64, stop: i64, reader: R&) -> bool {
    if start < sqlite::DIRECTORY_START || start >= stop || stop > sqlite::LIVE_INDEX_LIMIT { return false; }
    var pos = start;
    while pos < stop {
        let n = min(stop-pos,ZERO_BLOCK.len);
        if !check_lookup_reader(r,pos,ZERO_BLOCK[..n],true,reader) { return false; }
        pos += n;
    }
    return true;
}

fn clear_words(r: const WalReader&, start: i64, stop: i64) -> bool {
    var reader = ByteChecksum {};
    return clear_words_reader(r,start,stop,reader);
}

fn clear_generation_reader<S,R>(r: const WalReader&, observer: S&, reader: R&) -> bool {
    // WRITE excludes other publishers. No frame is visible at mxFrame=0.
    for slot in 1..5 {
        let mark = linux::load_acquire(r.region,100+4*slot);
        if mark != 0 && mark != 0xffffffff { return false; }
    }
    if !clear_words_reader(r,sqlite::DIRECTORY_START,16384,reader) { return false; }
    observer.phase("directory",0);
    if !clear_words_reader(r,16384,SHM_SIZE,reader) { return false; }
    linux::shared_barrier();
    return true;
}

fn clear_generation<S>(r: const WalReader&, observer: S&) -> bool {
    var reader = ByteChecksum {};
    return clear_generation_reader(r,observer,reader);
}

fn begin_generation<S,B>(r: const WalReader&, dir: const linux::Directory&, batch: const B&,
                       observer: S&) -> sqlite::Outcome {
    if r.slot != 0 || !empty_extent(r)
        || !separate_files(r.db,r.shm) { return sqlite::Outcome.RecoveryRequired; }
    var base: u8[>..] = [];
    var prefix: u8[>..] = [];
    var frames: u8[>..] = [];
    if !read_pinned(r,base,prefix,true) { return sqlite::Outcome.Rejected; }
    var salts: u8[8] = [0; 8];
    if !random_bytes(salts[..]) || salts[..] == r.header[32..40] { return sqlite::Outcome.Failed; }
    prefix.resize(32,0);
    sqlite::generation_header(prefix[..],salts[..]);
    if batch.encode_frames(base[..],sqlite::verified_seed(prefix[..]),frames).len != 0
        || frames.len/sqlite::FRAME_SIZE > sqlite::FIRST_REGION_FRAMES { return sqlite::Outcome.Rejected; }
    var buf: u8[>..] = [];
    return publish_generation(r,dir,prefix[..],frames[..],observer,buf);
}

fn publish_generation<S>(r: WalReader&, dir: const linux::Directory&, prefix: const u8[:],
                         frames: const u8[:], observer: S&, buf: u8[>..]&, coalesce: bool = false) -> sqlite::Outcome {
    var reader = ByteChecksum {};
    return publish_generation_reader(r,dir,prefix,frames,observer,buf,reader,coalesce);
}

fn publish_generation_reader<S,R>(r: WalReader&, dir: const linux::Directory&, prefix: const u8[:],
                                  frames: const u8[:], observer: S&, buf: u8[>..]&, reader: R&, coalesce: bool = false) -> sqlite::Outcome {
    buf.clear();
    zero_buffer(buf,SHM_SIZE);
    let readers = linux::lock_exclusive(r.shm,WAL_READ+1,4);
    if linux::lock_busy(readers) { return sqlite::Outcome.Busy; }
    if readers != 0 { return sqlite::Outcome.Failed; }
    let cleared = confirm_slot(r) && clear_generation_reader(r,observer,reader);
    if linux::unlock(r.shm,WAL_READ+1,4) != 0 || !cleared { return sqlite::Outcome.Failed; }
    observer.phase("locked",0);
    if !write_header(r,prefix,observer) { return sqlite::Outcome.Uncertain; }
    if linux::sync(dir) != 0 { return sqlite::Outcome.Uncertain; }
    observer.phase("namesync",0);
    return publish_frames(r,0,32,frames[..],buf[..],observer,0,coalesce);
}

fn write_header<S>(r: const WalReader&, header: const u8[:], observer: S&) -> bool {
    let n,rc = linux::write_at(r.log,0,header);
    if n != 32 || rc != 0 { return false; }
    observer.phase("walheader",0);
    if linux::sync(r.log) != 0 { return false; }
    observer.phase("headersync",0);
    return true;
}
