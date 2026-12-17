"""Separate schedstat diagnostic for unmodified L80 executables on Linux."""
from hashlib import sha256
from itertools import permutations
import os
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

import read_cost as io


def group(pid):
    # Only the disposable DD server and descendants in its new process group.
    pending=set()
    for name in os.listdir("/proc"):
        if name.isdecimal():
            try:
                if os.getpgid(int(name))==pid:
                    pending.add(int(name))
            except ProcessLookupError:
                pass
    assert pid in pending
    return pending


def counters(pid):
    tasks={}
    for root in group(pid):
        assert os.getpgid(root)==pid
        for path in Path("/proc",str(root),"task").iterdir():
            stat=(path/"stat").read_text().rsplit(")",1)[1].split()
            cpu,delay,_=map(int,(path/"schedstat").read_text().split())
            tasks[path.name,stat[19]]=(cpu,delay,int(stat[7]),int(stat[9]))
    return tasks


def profile(root,exe,tag,files,trial,frames=33,memory=None,mode="list",size=100000,process_cpu=None):
    processes=[]
    def sample(pid):
        if process_cpu is None:
            return counters(pid)
        return {k:(process_cpu(k),) for k in group(pid)}

    class Server(io.subprocess.Popen):
        def __init__(self,*args,**kwargs):
            super().__init__(*args,**kwargs)
            if self.args[0]==exe:
                processes.append(self.pid)

    class Clock:
        def __init__(self):
            self.start=None
            self.times=[]
        def __getattr__(self,name):
            return getattr(clock,name)
        def perf_counter_ns(self):
            pid,=processes
            if self.start is None:
                if memory and not self.times:
                    memory(pid,"health")
                self.before=sample(pid)
                self.start=clock.perf_counter_ns()
                return self.start
            end=clock.perf_counter_ns()
            after=sample(pid)
            if memory and len(self.times) in (0,31):
                memory(pid,"first" if not self.times else "last")
            common=self.before.keys() & after.keys()
            if process_cpu is not None:
                # Memory requests can launch a persistent guest process.
                # Charge its entire CPU since birth. Losing a process would
                # leave an unobservable interval and invalidates this run.
                assert self.before.keys() <= after.keys()
                self.times.append((end-self.start,sum(v[0] for v in after.values())
                                   -sum(v[0] for v in self.before.values()),len(after)))
                self.start=None
                return end
            changes=[tuple(a-b for a,b in zip(after[t],self.before[t])) for t in common]
            assert common and min(map(min,changes))>=0
            self.times.append((end-self.start,*map(sum,zip(*changes)),len(common),
                               len(after)-len(common),len(self.before)-len(common)))
            self.start=None
            return end

    clock=io.time
    monitor=Clock()
    with patch.object(io.subprocess,'Popen',Server),patch.object(io,'time',monitor):
        status,_,_=io.run(root,exe,tag=="stock",mode,size,files,frames,None,31,False)
    assert status==200 and len(monitor.times)==32
    if memory:
        return monitor.times
    for i,values in enumerate(monitor.times):
        print(tag,trial,i,*values,flush=True)


if __name__=="__main__":
    if not __debug__ or sqlite3.sqlite_version!="3.46.1" or len(sys.argv)!=4:
        raise SystemExit("Require pinned SQLite, assertions, stock, baseline and candidate")
    stock=Path(sys.argv[1])
    assert sha256(stock.read_bytes()).hexdigest()==io.STOCK
    providers=list(zip(["stock","baseline","candidate"],map(Path,sys.argv[1:])))
    for tag,exe in providers:
        print("Profile binary",tag,sha256(exe.read_bytes()).hexdigest(),flush=True)
    with TemporaryDirectory() as tmp:
        folder=Path(tmp)
        files=io.prepare(folder,stock,"list",100000)
        print("provider trial index elapsed cpu runqueue minor major stable added lost",flush=True)
        # All six orders twice to balance process position and to give
        # the tail more than seven samples per provider.
        for trial,order in enumerate(list(permutations(providers))*2):
            for tag,exe in order:
                profile(folder,exe,tag,files,trial)
