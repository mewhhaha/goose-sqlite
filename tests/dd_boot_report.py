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
IDENTITY={"fast":"5513497271583793ed30b989a1ef732f2d9f8058d4c846239ed9b17fe4af0569","release":"bf06487a385df02628ef0805a8af845bdee9f0d20fdb1d7a7db32f32387aba1d"}


def orders(tags,frames):
    if tags==TAGS:
        return list(permutations(tags))
    assert tags==TAGS+("identity",)
    # Each provider appears in each position and follows each other
    # provider once in a block. Repeat the primary 33-frame block.
    block=[tuple(tags[(i+j)%4] for j in (0,1,3,2)) for i in range(4)]
    return block+block[::-1] if frames==33 else block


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
    tags=tuple(bins)
    assert sequence==[(kind,f,t,tag) for kind in ("wall","cpu") for f in (33,1,0)
                      for t,order in enumerate(orders(tags,f)) for tag in order]
    assert len(set(bins.values()))==len(tags)
    profile=path.stem.split("-")[-1]
    fixed=(ROOT/f"7951dc8-{profile}.txt").read_text().splitlines()
    assert bins["stock"]==fixed[0].split()[-1] and bins["baseline"]==fixed[2].split()[-1]
    assert bins["unit"]==UNITS[profile]
    if "identity" in tags:
        assert bins["identity"]==IDENTITY[profile]
    print(path.name,bins[tags[-1]])
    print("Frames/provider | wall first p50,p95 then warm p50,p95 ms | CPU same | PSS health,first,last KiB | first RSS,private KiB")
    for f in (33,1,0):
        for tag in tags:
            def get(kind,t,*rest):
                return data.pop((f,tag,kind,t,*rest))
            wall,work=[],[]
            memory=[]
            for t in range(len(orders(tags,f))):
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
            if tag=="unit":
                unit_io=io
            if tag=="identity":
                assert io==unit_io
            if tag!="stock":
                for scans,floors,reads in [(106 if tag!="baseline" else 426,64 if tag!="baseline" else 32,io[:6]),(168,0,io[6:])]:
                    calls,size,_,wal,maps,extent=reads
                    assert size==calls*4096 and maps==(scans if f==33 else 0) and extent==maps*131072
                    n=426 if floors else 168
                    assert wal+extent==(32*n+scans*f*4120+4096*floors if f else 0),reads
    assert not data


def phase_report(path):
    """Verify every per-shard record from the release timer build."""
    prior="72a06836c68ebdfa9e72e37510ee2e126e6e0c62"
    current="c2ad3d4fc3406059fb9c1bd581ce2a5dc93a582a"
    header,*rows=path.read_text().splitlines()
    assert header=="provider trial index total slots open_io prefix schema maxima rows guards rest"
    entries={}
    for row in rows:
        key,*rest=row.split()
        shard=key=="SHARD"
        if shard:
            key=rest.pop(0)
        trial,index,*values=map(int,rest)
        k=key,trial,shard,index
        assert k not in entries and len(values)==(16 if shard else 9)
        entries[k]=values
    print("Median ms | storage | open and slots | prefix | catalog | MAX | checks | opens | fstat | close | other checks")
    for key,stats in ((prior,110),(current,60)):
        trials=[]
        for trial in range(4):
            samples=[entries.pop((key,trial,False,j)) for j in range(32)]
            total,slot,opened,prefix,catalog,maxima,*_=samples[0]
            assert all(min(row)>=0 and row[0]==sum(row[1:]) for row in samples)
            assert all(row[1]==row[2]==row[5]==0 for row in samples[1:])
            shards=[entries.pop((key,trial,True,j)) for j in range(32)]
            for v in shards:
                assert v[:3]==[2,2,3] and v[10:15:2]==[40,stats,30]
                assert min(v)>0 and v[-1]>=sum(v[9:15:2])
            v=list(map(sum,zip(*shards)))
            assert v[4]==maxima and v[3]<=prefix
            trials.append([total,slot+opened,prefix,catalog,maxima,v[-1],*v[9:15:2],v[-1]-sum(v[9:15:2])])
        print(key[:7],"|"," | ".join(f"{median(v)/1e6:.3f}" for v in zip(*trials)))
    assert not entries


if __name__=="__main__":
    if not __debug__ or len(sys.argv)<2:
        raise SystemExit("Supply one or more checked BOOT data files")
    for arg in sys.argv[1:]:
        (phase_report if arg.endswith("-storage.dat") else report)(Path(arg))
