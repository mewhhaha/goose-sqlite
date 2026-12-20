namespace linux;

import linux.file;

// Linux OFD locks conflict with POSIX locks, including from stock SQLite.
// A separate open owns a separate lock set. Dup and fork share ownership.
extern fn ofd(fd: i64, start: i64, size: i64, op: i64) -> i64 = "gl_ofd";

inline fn lock_shared(file: const File&, start: i64, size: i64) -> i64 {
    return ofd(file.handle-1, start, size, 0);
}

inline fn lock_exclusive(file: const File&, start: i64, size: i64) -> i64 {
    return ofd(file.handle-1, start, size, 1);
}

inline fn unlock(file: const File&, start: i64, size: i64) -> i64 {
    return ofd(file.handle-1, start, size, 2);
}

// Return 1 if another owner conflicts with an exclusive lock, 0 if free,
// or a negative errno. The query is advisory and does not acquire a lock.
inline fn lock_conflict(file: const File&, start: i64, size: i64) -> i64 {
    return ofd(file.handle-1, start, size, 3);
}

fn lock_busy(rc: i64) -> bool { rc == -11 || rc == -13 }
