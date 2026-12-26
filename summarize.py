import csv
import sys
from statistics import mean, stdev

with open(sys.argv[1]) as stream:
    rows = list(csv.DictReader(stream))
pairs = {}
for r in rows:
    key = (r["policy"],) + tuple(int(r[k]) for k in ("rate", "delay_ms", "seed"))
    pair = pairs.setdefault(key, {})
    assert r["mode"] not in pair
    pair[r["mode"]] = r
    assert 0 <= int(r["common_at_end"]) <= int(r["unique_after_sync"]) <= key[1]*20
    assert int(r["unique_after_sync"])+int(r["duplicates"]) <= int(r["retained"])*64
assert len(pairs) == 320
print("policy,input_tps,delay_ms,chain_tps,dag_tps,gain_pct,delta_tps,paired_ci95_low,paired_ci95_high,dag_duplicate_pct")
for policy in ("fifo", "local"):
    for rate in (400, 1600):
        for delay in (0, 30, 80, 150):
            chain, dag, dup = [], [], []
            for seed in range(1,21):
                pair = pairs[policy,rate, delay, seed]
                a, b = pair["chain"], pair["dag"]
                assert a["proposed"] == b["proposed"] == b["retained"]
                assert int(a["duplicates"]) == 0
                chain.append(float(a["common_tps"]))
                dag.append(float(b["common_tps"]))
                d = int(b["duplicates"])
                dup.append(100*d/(d+int(b["unique_after_sync"])))
            if delay == 0:
                assert chain == dag
            delta = [y-x for x,y in zip(chain,dag)]
            m = mean(delta)
            half = 2.093*stdev(delta)/len(delta)**0.5
            metrics = [mean(chain),mean(dag),100*m/mean(chain),m,m-half,m+half,mean(dup)]
            print(policy,rate,delay,*(f"{v:.2f}" for v in metrics),sep=",")
