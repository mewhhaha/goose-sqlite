"""Select this checkout in a disposable Linux L49 registration build."""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]


def stage(integration):
    source = integration/"sql_registration.py"
    text = source.read_text()
    start = text.index('OWNER = "')
    end = text.index("    # The sibling owns SQL",start)
    source.write_text(text[:start]+'''OWNER = "local worktree"


def build(work, checkout, src):
    for name in ("sqlite","vendor/dd-abi"):
        shutil.copytree(checkout/name,work/name)
    for name in ("sqlite.goose","tests/dd/sql_trace.goose","tests/dd/points.goose","tests/dd/cache.goose",
                 "scripts/dd_relocate.py","scripts/dd_link.py","scripts/dd_observer.py",
                 "scripts/dd_cache_stage.py","scripts/reference.sh"):
        (work/name).parent.mkdir(exist_ok=True,parents=True)
        shutil.copy2(checkout/name,work/name)
    # No provisioning, checkpoint or write privileges for the ABI verifier.
    fixture = work/"tests/dd/sql_trace.goose"
    body = fixture.read_text()
    for grant,count in (("allow_writes = true;",5),("allow_checkpoints = true;",4),
                        ("allow_storage_init = true;",1),("allow_control_init = true;",1),
                        ('allow_control_init = op == "init" || op == "start-save";',1)):
        marker = "ddsql::"+grant
        if body.count(marker)!=count:
            raise ValueError("review owner grants")
        body = body.replace(marker,"")
    if "ddsql::allow_" in body:
        raise ValueError("unexpected grant")
    fixture.write_text(body)
    for pkg in ("877b00bd5ab6a3792fdffebd4aeebe0b8178df3c21f0e06f6a3c5186f7a799d9",
                "0a459adaffd901109f7811ab65f58e7a957b4907d05539cf3d1184efdcde0468"):
        (work/"toolchain").mkdir(exist_ok=True)
        if (checkout/"toolchain"/pkg).is_file():
            shutil.copy2(checkout/"toolchain"/pkg,work/"toolchain"/pkg)
'''+text[end:])


if __name__=="__main__":
    stage(Path(sys.argv[1]))
