"""Build just the signed ordinary server. No transport or unrelated integration runs."""
from hashlib import sha256
from pathlib import Path
import os
import shutil
import subprocess
import sys
from types import SimpleNamespace
from unittest.mock import patch

import full_dd_native as native
import live_registered
import read_cost


class Built(Exception):
    pass


def build(checkout,rev,codecs,https,out):
    assert os.environ["GOOSEW_DAEMON"]=="0" and rev!=native.INDEXED
    args=SimpleNamespace(checkout=checkout,codecs=codecs,https=https,sockets=False,
                         callbacks=False,exercise_js=False,deployment=True,persist=True)
    install=live_registered.install
    audit=native.native_audit.static_elf

    def ordinary(tree):
        install(tree)
        live_registered.install_snapshot(tree)
        read_cost.install_scope(tree)

    def save(server):
        audit(server)
        if server.name=="native.elf":
            shutil.copy2(server,out)
            raise Built

    # Stop after the pinned host checks imports, audits the direct compilers
    # and checks the static ELF. All runtime testing is in dd_sidecars.py.
    with patch.object(live_registered,"install",ordinary),patch.object(native.native_audit,"static_elf",save):
        try:
            native.check(args,rev)
        except Built:
            result=subprocess.run([out,"--","--help"],env={},capture_output=True,check=True,timeout=15)
            assert not result.stderr and result.stdout.startswith(b"Usage: dd_server ")
            print("Sidecar server SHA256",sha256(out.read_bytes()).hexdigest())
            return
        raise RuntimeError("ordinary server was not built")


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("Assertions required")
    root,rev,codecs,https,out=sys.argv[1:]
    build(Path(root),rev,Path(codecs),Path(https),Path(out))
