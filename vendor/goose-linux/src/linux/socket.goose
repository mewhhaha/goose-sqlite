namespace linuxabi;

// wtime src/aot/support/runner.goose. All slice lengths here are byte counts.
// The runner translates memory64 offsets and checks ranges before host access.
extern fn socket(op: i64, fd: i64, arg: i64, data: u8[:]) -> i64 = "wt_socket";
const CREATE: i64 = 0;
const BIND: i64 = 1;
const CONNECT: i64 = 2;
const LISTEN: i64 = 3;
const ACCEPT: i64 = 4;
const LOCAL: i64 = 5;
const ERROR: i64 = 8;
const POLL: i64 = 9;
