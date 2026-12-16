PRAGMA page_size = 512;
CREATE TABLE samples(id INTEGER PRIMARY KEY, number, ratio, label, data);
INSERT INTO samples VALUES
  (-9223372036854775808, -9223372036854775808, -1.25, 'goose 🪿', X'00FF80'),
  (-1, -8388608, 0.125, 'a'||char(0)||'b', X''),
  (0, 0, NULL, '', NULL),
  (127, 1, 1.0, 'quotes " and \'||char(10), X'CAFE'),
  (128, -128, -3.5, '你好', zeroblob(473)),
  (16384, -129, 1e100, 'overflow', zeroblob(1702)),
  (72057594037927935, -2147483648, 5e-324, '8 bytes', randomblob(950)),
  (72057594037927936, -140737488355328, 1e308, '9 bytes', randomblob(7013)),
  (9223372036854775807, 9223372036854775807, 9.5, NULL, X'12');
CREATE INDEX labels ON samples(label);
CREATE VIEW labels_only AS SELECT label FROM samples;
CREATE TRIGGER flag AFTER DELETE ON samples BEGIN SELECT 1; END;
CREATE TABLE empty(x);
CREATE TABLE keyed(k TEXT PRIMARY KEY) WITHOUT ROWID;

-- A synthetic state shard with DD's physical KV and version floor layout.
CREATE TABLE state_floor(singleton INTEGER PRIMARY KEY, version INTEGER NOT NULL);
INSERT INTO state_floor VALUES(1, 4001);
CREATE TABLE worker_kv(
  worker TEXT NOT NULL, binding TEXT NOT NULL, key TEXT NOT NULL,
  value BLOB NOT NULL, encoding TEXT NOT NULL, deleted INTEGER NOT NULL,
  version INTEGER NOT NULL, PRIMARY KEY(worker, binding, key)
);
WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<4001)
INSERT INTO worker_kv SELECT 'demo','cache',printf('item-%04d',i),
  zeroblob(i%120),'raw',i%3=0,i FROM seq;
