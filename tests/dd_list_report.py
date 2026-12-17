"""Check and summarize the two independent release list diagnostics."""
from pathlib import Path
from statistics import median
import sys

from dd_read_report import parse, ranks

PINS = {"61de324ca4b111727ff335e993e2d7828b74c340":"baseline",
        "7951dc83b8bf7b4ebf55a0f2392c7f5987250f7f":"candidate",
        "fb86ea6cc5822205a1b24ab641d0720575287c00":"candidate"}


def hashes(path,prefix):
    items = [s.split()[2:] for s in Path(path).read_text().splitlines() if s.startswith(prefix)]
    assert len(items)==3
    result = dict(items)
    assert set(result)=={"stock","baseline","candidate"}
    return result


def cold_io(path):
    # Warm counts are already checked by dd_read_report.parse. Require
    # all 384 startup scans and all 42 list scans on BOTH Goose builds.
    first = {}
    for line in Path(path).read_text().splitlines():
        if line.startswith("IO list 33 ") and " ordinary " in line:
            first[line.split()[3]] = list(map(int,line.split(" first ")[1].split()))
    assert first["baseline"] == first["candidate"]
    base_calls,base,wal_calls,wal,maps,mapped = first["candidate"]
    scans = 32*12+42
    assert base_calls==768 and base==4096*base_calls
    assert maps==scans and mapped==maps*131072
    assert wal_calls==scans*3+32 and wal+mapped==scans*(32+4120*33)+32*4096
    print("First HTTP list, pread and WAL map counts and bytes",first)


def records(path,phases):
    providers = set(PINS.values()) if phases else {"stock","baseline","candidate"}
    rows = {p:{} for p in providers}
    revisions = set()
    for line in Path(path).read_text().splitlines():
        if not line:
            continue
        provider,*data = line.split()
        if provider not in (PINS if phases else providers):
            continue
        revisions.add(provider)
        tag = PINS[provider] if phases else provider
        trial,index,*values = map(int,data)
        assert (trial,index) not in rows[tag] and min(values)>=0 and values[0]>0
        if phases:
            assert len(values)==9 and sum(values[1:])==values[0]
            assert min(values[3:5])>0 and min(values[6:])>0
            assert all((values[k]>0)==(index==0) for k in [1,2,5])
        else:
            # No interval with incomplete accounting belongs in the report.
            assert len(values)==8 and values[1]>0 and values[5]>0 and values[6:]==[0,0]
        rows[tag][trial,index] = values
    assert len(revisions)==len(providers)
    trials = 4 if phases else 12
    for provider in sorted(providers):
        assert set(rows[provider])=={(i,j) for i in range(trials) for j in range(32)}
        first = [v for (_,j),v in rows[provider].items() if j==0]
        warm = sorted(v for (_,j),v in rows[provider].items() if j!=0)
        p50,p95 = ranks([v[0] for v in warm])
        slow = [v for v in warm if v[0]>=p95]
        print(provider,"warm p50/p95 ms",f"{p50/1e6:.3f}",f"{p95/1e6:.3f}")
        for key,samples in [("first",first),("warm",warm),(">=p95",slow)]:
            print(provider,key,len(samples),*(f"{median(col)/1e6:.3f}" if phases or i<3
                  else median(col) for i,col in enumerate(zip(*samples))))


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=4:
        raise SystemExit("Usage with assertions enabled: dd_list_report.py RELEASE TASKS PHASES")
    release,tasks,phases = sys.argv[1:]
    parse(release)
    cold_io(release)
    assert hashes(release,"Matched binary ")==hashes(tasks,"Profile binary ")
    print("HTTP medians: wall CPU runqueue (ms), minor major stable added lost")
    records(tasks,False)
    print("Storage medians (ms): total slots open_io prefix schema maxima rows guards rest")
    records(phases,True)
