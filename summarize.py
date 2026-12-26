"""Validate the complete paired grid before replacing published CSVs."""
import csv
import sys
from itertools import product
from statistics import mean, stdev

groups = {}
with open(sys.argv[1]) as stream:
    for row in csv.DictReader(stream):
        mode, policy = row.pop("mode"), row.pop("policy")
        tps = float(row.pop("common_tps"))
        r = {k: int(v) for k,v in row.items()}
        key = policy, r["rate"], r["delay_ms"], r["up"], r["kib"]
        pair = groups.setdefault(key, {}).setdefault(r["seed"], {})
        assert mode in ("dag", "chain") and mode not in pair
        assert r["down"] == 2*r["up"]
        assert 0 <= r["common_at_end"] <= r["unique_after_sync"] <= r["rate"]*20
        assert tps == r["common_at_end"]/20
        assert (r["duplicates"]+r["unique_after_sync"])*200 <= r["block_bytes"] <= r["proposed"]*r["kib"]*1024
        assert r["wire_bytes"] > 7*r["block_bytes"]
        pair[mode] = dict(r,tps=tps)

grid = list(product(("fifo","local"), (400,1600), (30,80), (5,10,100), (16,32,64)))
assert set(groups) == set(grid)
print("policy,input_tps,delay_ms,up_mbps,down_mbps,kib,chain_tps,dag_tps,gain_pct,delta_tps,ci95_low,ci95_high,dag_dup_pct,chain_drain_ms,dag_drain_ms,chain_mean_block_kib,dag_mean_block_kib,chain_load_pct,dag_load_pct,chain_bytes_per_tx,dag_bytes_per_tx,bytes_saved_pct")
for key in grid:
    policy,rate,delay,up,kib = key
    pairs = groups[key]
    assert set(pairs) == set(range(1,21))
    for pair in pairs.values():
        a,b = pair["chain"],pair["dag"]
        assert a["proposed"] == b["proposed"] == b["retained"]
        assert a["duplicates"] == 0 and a["retained"] <= a["proposed"]
    chain,dag = [[p[m] for p in pairs.values()] for m in ("chain","dag")]
    delta = [b["tps"]-a["tps"] for a,b in zip(chain,dag)]
    m = mean(delta)
    half = 2.093*stdev(delta)/len(delta)**0.5
    base = mean(a["tps"] for a in chain)
    metrics = [base,base+m,100*m/base,m,m-half,m+half,
               mean(100*b["duplicates"]/(b["duplicates"]+b["unique_after_sync"]) for b in dag)]
    for metric in (lambda r:r["drain_ms"], lambda r:r["block_bytes"]/r["proposed"]/1024,
                   lambda r:100*r["wire_bytes"]*8/(8*20*up*1e6)):
        metrics.extend(mean(map(metric,rows)) for rows in (chain,dag))
    # Pool the 20 runs before division so each common transaction has equal weight.
    def bytes_per_tx(rows):
        count = sum(r["common_at_end"] for r in rows)
        return sum(r["wire_bytes"] for r in rows) / count if count else None

    a_bytes, b_bytes = map(bytes_per_tx, (chain, dag))
    saved = 100 * (1 - b_bytes / a_bytes) if a_bytes and b_bytes else None
    metrics.extend((a_bytes, b_bytes, saved))
    print(policy,rate,delay,up,2*up,kib,*(f"{v:.2f}" if v is not None else "" for v in metrics),sep=",")
