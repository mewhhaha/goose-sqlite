"""Optional provider comparison using DD's unmodified standalone builder."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

DD="2ee9304f0a3d877faef578594060a46b8b577e1a"
MANIFEST={"codecs":"96d14e9efafcd549f9ce891a99549c5d84675550",
          "https":"a1437881cddd78d3647509521a8a8b567e591621",
          "linux":"5eeba509e22ffe715d90b89520ef24ce1a660ad7",
          "sqlite":"0ab979907b23aec2619040a25dc16e4b53a198ed"}
CURRENT="cc7f68f412982be23d8df744fff9cdd3cb2fcd63"


def clean(root):
    def git(*args):
        return subprocess.check_output(["git","-C",root,*args],text=True).strip()
    assert git("rev-parse","HEAD")==DD and not git("status","--porcelain")
    assert json.loads((root/"experiments/standalone/providers.json").read_text())==MANIFEST


def build(root,profile,dest):
    clean(root)
    os.chdir(root)
    sys.path.insert(0,str(root/"tests"))
    import goose_server as dd
    from goose_host import checkout
    assert dd.PROVIDERS==MANIFEST
    subprocess.run(["git","-C",checkout("sqlite"),"diff","--exit-code",MANIFEST["sqlite"],
                    CURRENT,"--","vendor/dd-abi","scripts/dd_link.py","sqlite/sql_abi.goose"],check=True)
    opt={"fast":"-O0","release":"-O2"}[profile]
    goosew=Path(os.environ["GOOSEW"]).resolve()
    os.environ.update(GOOSEW_DAEMON="0",GOOSE_OPT=opt,TMPDIR=str(dd.OUT),
                      PATH=str(goosew.parent)+":"+os.environ["PATH"])
    # Only this process uses the alternative pin. Keep the original
    # manifest and the two primary build.sh artifacts untouched.
    dd.PROVIDERS=dict(MANIFEST,sqlite=CURRENT)
    with tempfile.TemporaryDirectory(dir=dd.OUT) as tmp:
        src=dd.OUT/"scriptw-c8653ea08f508f2dc5421a0f0d5c770495de779b-codecs"
        wt=dd.OUT/"wtime-5287bd3ca8a20a3f81ce283a4d1ff4eec2732b3a"
        bootstrap=root/"toolchain/wtime-v0.17.4/wtime-aot"
        _,elf=dd.build(Path(tmp),str(goosew),src,str(wt),str(bootstrap),opt)
        clean(root)
        with dest.open("xb") as out, elf.open("rb") as binary:
            shutil.copyfileobj(binary,out)
        dest.chmod(0o700)
        print(CURRENT,profile,hashlib.sha256(dest.read_bytes()).hexdigest())


if __name__=="__main__":
    if not __debug__: raise SystemExit("assertions required")
    build(Path(sys.argv[1]).resolve(),sys.argv[2],Path(sys.argv[3]).resolve())
