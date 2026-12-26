"""Aggregate by paired seed. Latencies are means of within-run quantiles."""
import csv
import sys
from statistics import mean, stdev
from itertools import product

groups = {}
with open(sys.argv[1]) as f:
    for line in csv.DictReader(f):
        mode = line.pop("mode")
        key = tuple(line.pop(k) for k in ("profile","up","kib","policy","relay","depth"))
        r = {k:int(v) for k,v in line.items()}
        pair = groups.setdefault(key,{}).setdefault(r["seed"],{})
        assert mode not in pair and r["delay"] == 80
        assert 0 <= r["confirmed"] <= r["valid"] <= 30400
        assert 0 <= r["rolled"] <= r["exposed"] <= 8*32000
        assert r["retained"] <= r["proposed"] and r["p99_us"] >= r["p95_us"]
        assert mode != "chain" or r["conflicts"] == 0
        assert key[4] != "full" or r["misses"] == 0
        pair[mode] = r

grid = list(product(["normal"],["100","10"],["32","64"],["local","fifo"]))
grid += [(p,"100","32","local") for p in ["weak","pause"]]
assert len(groups) == len(grid)*4
out = csv.writer(sys.stdout,lineterminator="\n")
fields = ["tps","rollback_pct","p95_s","p99_s","drain_s","MB","rejected","node0_tps","peers_tps","missing_refs","nonempty"]
out.writerow(["profile","up","kib","policy","relay","depth","delta","lo","hi"]+
             [m+"_"+k for m in ("chain","dag") for k in fields])
for prefix in grid:
    for relay,depth in product(["full","compact"],["2","6"]):
        key = prefix+(relay,depth)
        seeds = groups[key]
        assert set(seeds)==set(range(1,21))
        diff=[]
        for seed,p in seeds.items():
            assert set(p)=={"chain","dag"} and p["chain"]["proposed"]==p["dag"]["proposed"]
            diff.append((p["dag"]["confirmed"]-p["chain"]["confirmed"])/20)
            if depth=="6":
                for mode,r in p.items():
                    shallow=groups[prefix+(relay,"2")][seed][mode]
                    assert r["confirmed"] <= shallow["confirmed"]
                    assert r["bytes"] == shallow["bytes"]
        d=mean(diff)
        half=2.093*stdev(diff)/20**0.5
        values=[d,d-half,d+half]
        for mode in ["chain","dag"]:
            a=[p[mode] for p in seeds.values()]
            def avg(k):
                return mean(r[k] for r in a)
            nonempty=[r for r in a if r["confirmed"]]
            values.extend([avg("confirmed")/20,
                100*avg("rolled")/avg("exposed") if avg("exposed") else None,
                *[mean(r[k] for r in nonempty)/1e6 if nonempty else None for k in ["p95_us","p99_us"]],
                avg("drain_us")/1e6,avg("bytes")/1e6,avg("conflicts"),
                avg("node0")/20,avg("others")/140,avg("misses"),len(nonempty)])
        out.writerow([*key,*["" if x is None else f"{x:.4f}" for x in values]])
