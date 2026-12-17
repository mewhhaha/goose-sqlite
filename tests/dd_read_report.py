"""Verify L80 logs and print pooled warm p50/p95 with first requests separate."""
from collections import defaultdict
from math import ceil
from pathlib import Path
import sys


def parse(path):
    binaries, samples, matches, io = {}, {}, {}, {}
    for line in Path(path).read_text().splitlines():
        if line.startswith("Matched binary "):
            _,_,tag,digest = line.split()
            assert tag not in binaries and len(bytes.fromhex(digest))==32
            binaries[tag] = digest
        elif line.startswith(("SAMPLES_NS ","MATCH ")):
            kind,trial,mode,frames,tag,policy,*values = line.split()
            key = mode,int(frames),policy,tag,int(trial)
            if kind=="SAMPLES_NS":
                assert key not in samples
                samples[key] = list(map(int,values))
            else:
                assert key not in matches
                matches[key] = list(map(float,values))
        elif line.startswith(("IO list ","IO default ","IO point ")):
            _,mode,frames,tag,policy,per,request,*values = line.split()
            key = mode,int(frames),policy,tag
            assert key not in io and per=="per" and request=="request"
            assert len(values)==13 and values[6]=="first"
            io[key] = list(map(float,values[:6]))
    assert binaries["stock"]=="38ab9ebcaff9c8696d4026b0a59167ed4518f2dcd498faa689808e5cb3a86179"
    assert set(binaries)=={"stock","baseline","candidate"} and len(set(binaries.values()))==3
    expected = set()
    for mode in ("list","point","default"):
        for frames in ((0,1,33) if mode=="list" else (1,33)):
            for tag in binaries:
                for policy in (("ordinary","scope") if mode=="list" and frames and tag!="stock" else ("ordinary",)):
                    key = mode,frames,policy,tag
                    count = 4 if mode=="list" and frames==33 else 2
                    expected.update((*key,i) for i in range(count))
                    if tag=="stock":
                        assert io[key]==[0]*6
                    else:
                        calls,base,preads,wal,maps,mapped = io[key]
                        assert calls==dict(list=224,point=7,default=61)[mode] and base==calls*4096
                        n = 42 if mode=="list" else 1
                        scans = 32 if policy=="scope" else n
                        assert preads==(n+2*scans if frames else 0)
                        assert maps==(scans if frames==33 else 0) and mapped==maps*131072
                        assert wal+mapped==(n*32+scans*frames*4120 if frames else 0)
    assert set(samples)==set(matches)==expected
    assert set(io)=={k[:-1] for k in expected}
    for key,raw in samples.items():
        assert len(raw)==32 and min(raw)>0
        assert matches[key]==[round(v/1e6,3) for v in (raw[0],*ranks(raw[1:]))]
    return samples


def ranks(values):
    ordered = sorted(values)
    return [ordered[ceil(len(values)*p)-1] for p in (0.5,0.95)]


def report(path):
    data = parse(path)
    groups = defaultdict(list)
    for key in sorted(data):
        groups[key[:-1]].append(data[key])
    print(Path(path).name,"fixture frames policy provider warm_n p50_ms p95_ms first_ms_in_trial_order")
    for key,batches in groups.items():
        warm = [n for batch in batches for n in batch[1:]]
        print(*key,len(warm),*(f"{v/1e6:.3f}" for v in ranks(warm)),
              *(f"{batch[0]/1e6:.3f}" for batch in batches))


if __name__=="__main__":
    if not __debug__ or len(sys.argv)<2:
        raise SystemExit("Usage with assertions enabled: dd_read_report.py LOG ...")
    for path in sys.argv[1:]:
        report(path)
