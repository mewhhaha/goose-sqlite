"""Check archived process, memory and I/O rows before summarizing."""
from itertools import permutations
from math import ceil
from pathlib import Path
from statistics import median
import sys


ROOT=Path(__file__).resolve().parents[1]/"benchmarks/dd-reads"
UNITS={"release":"4ff960b190a22714b7fae4ab8cc9955e0f9b8ab7bdf5f9cfbef7c08c7a3e225e",
       "fast":"7d52dd3edb712df07d927b666bdef578a92950db2864dfe7cbb9d110123c8b64"}
TAGS=("stock","baseline","unit")
ORDERS=list(permutations(TAGS))


def quantiles(values):
    return [median(values), sorted(values)[ceil(.95*len(values))-1]]


def times(rows):
    samples=[x for row in rows for x in row[1:]]
    return " / ".join(f"{v/1e6:.3f}" for v in
                      quantiles([row[0] for row in rows])+quantiles(samples))


def report(path):
    data={}
    bins={}
    sequence=[]
    for line in path.read_text().splitlines():
        marker,kind,*parts=line.split()
        assert marker=="BOOT"
        if kind=="binary":
            tag,digest=parts
            assert tag not in bins and len(bytes.fromhex(digest))==32
            bins[tag]=digest
            continue
        frames,trial,tag,*row=parts
        key=(int(frames),tag,kind,int(trial))
        if kind in ("cpu","memory"):
            key+= (row.pop(0),)
        assert key not in data,key
        data[key]=list(map(int,row))
        if kind=="wall" or kind=="cpu" and key[-1]=="0":
            sequence.append((kind,int(frames),int(trial),tag))
    assert sequence==[(kind,f,t,tag) for kind in ("wall","cpu") for f in (33,1,0)
                      for t,order in enumerate(ORDERS) for tag in order]
    assert tuple(bins)==TAGS and len(set(bins.values()))==3
    profile=path.stem.split("-")[-1]
    fixed=(ROOT/f"7951dc8-{profile}.txt").read_text().splitlines()
    assert bins["stock"]==fixed[0].split()[-1] and bins["baseline"]==fixed[2].split()[-1]
    assert bins["unit"]==UNITS[profile]
    print(path.name,bins["unit"])
    print("Frames/provider | wall first p50,p95 then warm p50,p95 ms | CPU same | PSS health,first,last KiB | first RSS,private KiB")
    for f in (33,1,0):
        for tag in TAGS:
            def get(kind,t,*rest):
                return data.pop((f,tag,kind,t,*rest))
            wall,work=[],[]
            memory=[]
            for t in range(6):
                wall.append(get("wall",t))
                assert len(wall[-1])==32 and min(wall[-1])>0
                work.append([])
                for i in range(32):
                    elapsed,cpu,delay,minor,major,stable,added,lost=get("cpu",t,str(i))
                    assert min(elapsed,stable)>0 and min(cpu,delay,minor,major)>=0 and added==lost==0
                    work[-1].append(cpu)
                mem=[get("memory",t,k) for k in ("health","first","last")]
                for count,rss,pss,private in mem:
                    assert count>0 and rss>=pss>=private>0
                memory.append([*(v[2] for v in mem),mem[1][1],mem[1][3]])
            print(f,tag,"|",times(wall),"|",times(work),"|",*map(median,zip(*memory)))
            io=get("io",0)
            assert len(io)==12 and min(io)>=0
            if tag!="stock":
                for scans,floors,reads in [(106 if tag=="unit" else 426,64 if tag=="unit" else 32,io[:6]),(168,0,io[6:])]:
                    calls,size,_,wal,maps,extent=reads
                    assert size==calls*4096 and maps==(scans if f==33 else 0) and extent==maps*131072
                    n=426 if floors else 168
                    assert wal+extent==(32*n+scans*f*4120+4096*floors if f else 0),reads
    assert not data


if __name__=="__main__":
    if not __debug__ or len(sys.argv)<2:
        raise SystemExit("Supply one or more checked BOOT data files")
    for arg in sys.argv[1:]:
        report(Path(arg))
