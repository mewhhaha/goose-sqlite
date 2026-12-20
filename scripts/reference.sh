#!/usr/bin/env bash
# Source after building to put only pinned reference tools on the test path.
set -euo pipefail
mkdir -p toolchain
pin() {
    local url="$1" digest="$2" file="toolchain/$2"
    if [[ ! -f "$file" ]]; then
        curl -fsSL --retry 3 "$url" -o "$file.tmp"
        mv "$file.tmp" "$file"
    fi
    echo "$digest  $file" | sha256sum --check --status || {
        echo "Checksum mismatch for $url" >&2
        return 1
    }
}

debian=https://deb.debian.org/debian/pool/main/s/sqlite3
cli=877b00bd5ab6a3792fdffebd4aeebe0b8178df3c21f0e06f6a3c5186f7a799d9
lib=0a459adaffd901109f7811ab65f58e7a957b4907d05539cf3d1184efdcde0468
pin "$debian/sqlite3_3.46.1-7+deb13u2_amd64.deb" "$cli"
pin "$debian/libsqlite3-0_3.46.1-7+deb13u2_amd64.deb" "$lib"
extract_deb() {
    local deb="$1" dest="$2"
    if command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -x "$deb" "$dest"
        return
    fi
    local abs tmp
    abs=$(realpath "$deb")
    tmp=$(mktemp -d)
    mkdir -p "$dest"
    (cd "$tmp" && ar x "$abs")
    tar -xf "$tmp"/data.tar.* -C "$dest"
    rm -rf "$tmp"
}

extract_deb "toolchain/$cli" toolchain/oracle
extract_deb "toolchain/$lib" toolchain/oracle
export PATH="$PWD/toolchain/oracle/usr/bin:$PATH"
export LD_LIBRARY_PATH="$PWD/toolchain/oracle/usr/lib/x86_64-linux-gnu"
export PYTHONNOUSERSITE=1
/usr/bin/python3 - <<'PY'
import sqlite3, subprocess
source = "2024-08-13 09:16:08 c9c2ab54ba1f5f46360f1b4f35d849cd3f080e6fc2b6c60e91b16c63f69aalt1"
print("SQLite oracle:", source)
if sqlite3.connect(":memory:").execute("select sqlite_source_id()").fetchone()[0] != source:
    raise SystemExit("Wrong Python SQLite library")
if source not in subprocess.check_output(["sqlite3", "-version"], text=True):
    raise SystemExit("Wrong SQLite shell")
PY
