# Replay DD 2ee9304

Run from the goose-sqlite root on Linux x86-64. The [comparison](../../DD_INTEGRATED.md)
uses the ordinary DD server. No service, deployment endpoint, live data
directory or test fault controls are involved. The build needs the
[DD prerequisites](https://github.com/mewhhaha/dd/blob/2ee9304f0a3d877faef578594060a46b8b577e1a/docs/development.md#standalone-goose-server),
GCC 14.2, Python 3.13, Git, strace, GNU binutils, pkg-config and
Debian 13 development packages for curl, OpenSSL, Brotli, zlib and
Zstandard. Use SQLite 3.46.1-7+deb13u2 with its development package.
The SQLite library and development .deb digests are
`0a459adaffd901109f7811ab65f58e7a957b4907d05539cf3d1184efdcde0468`
and `56e1945d52292b506c1f0bcb77543fea289ccee857c478dcddded40226e1594d`.
The driver checks the linked library and guest digests. The recorded
run used locally extracted packages with pkg-config and the loader
pointing to their private installation prefix.

Set DD, GOOSE_CODECS, GOOSE_HTTPS and GOOSE_LINUX to absolute paths
of trusted local git repositories containing the pinned commits.
Set GOOSEW to the absolute path of goosew v2026.6-2. DD verifies the
Scriptw and wtime archives. Sibling providers are read by git archive.
Use clean checkouts, a private temporary filesystem with executable
permissions and network access to the pinned build inputs. Build
and time in separate steps.

```bash
set -euo pipefail
umask 077
export GOOSE_CODECS GOOSE_HTTPS GOOSE_LINUX GOOSEW
export GOOSE_SQLITE="$PWD" CC=gcc GOOSEW_DAEMON=0 PATH="/usr/bin:$PATH"
unset DD_FAST DD_BUILD_NATIVE_GUEST WTIME_AOT
echo "ff1c2c8854fac062aad1005911e7b74198b1ce471d68cd40823cda22379fad75  $GOOSEW" | sha256sum -c -
w=$(mktemp -d)
rev=2ee9304f0a3d877faef578594060a46b8b577e1a
for arm in dd native; do
    git clone -q --no-hardlinks --no-checkout "$DD" "$w/$arm"
    git -C "$w/$arm" checkout -q --detach "$rev"
done
(cd "$w/native" && ./build.sh server) >"$w/native.log" 2>&1
for p in fast release; do
    opt=-O0
    if [[ $p == release ]]; then opt=-O2; fi
    (cd "$w/dd" && GOOSE_OPT="$opt" ./build.sh server-goose) >"$w/$p.log" 2>&1
    cp "$w/dd/out/dd_server_goose" "$w/$p"
done
for p in fast release; do
    /usr/bin/python3 -B tests/dd_provider_arm.py "$w/dd" "$p" "$w/current-$p" >"$w/current-$p.log" 2>&1
done
for p in release fast; do
    /usr/bin/python3 -B tests/dd_integrated.py "$w" "$p" >"$w/$p.dat"
done
for p in release fast; do
    /usr/bin/python3 -B tests/dd_integrated.py "$w" "$p" --account >"$w/$p-account.dat"
done
/usr/bin/python3 -B tests/dd_integrated_report.py --local-native "$w/native/out/dd_server" "$w/release.dat" "$w/fast.dat"
```

The native oracle embeds the absolute guest path, so its binary hash
can change with the temporary checkout. The local option checks the
hash of that build. Archived results require the recorded native digest.
Both modes require the exact profile-specific standalone binaries.
Review any changed toolchain or pins before accepting a different build.

To score the checked-in data without building, run this from the repository root.

```bash
/usr/bin/python3 -B tests/dd_integrated_report.py benchmarks/dd-2ee9304/{release,fast}.dat
```

The report also requires the adjacent `*-account.dat` recordings.
A complete recording that misses the runtime target exits 2.
A pin, order, sync, dimension or completion mismatch fails separately.

* Headers identify DD, profile, manifest and alternate SQL pins, then
  SHA-256 for SQLite, the native guest, native server, manifest server
  and alternate server.
* Sync rows record successful shard-WAL and total sync counts per write.
* Wall rows give trial, arm, case, launch-to-ready ns, launch-to-first-public-reply
  ns and individual HTTP durations in ns.
* CPU rows give trial, arm, case, live process CPU at readiness, final
  process count and per-request CPU deltas in ns.
* Account rows give trial, arm, case, live CPU at readiness, waited-for
  child CPU as Linux clock ticks converted to ns and final process count.
