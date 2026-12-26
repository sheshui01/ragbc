"""Run from the repository root after make run."""
import csv
import statistics
import subprocess

groups = {}
for trial in range(11):
    result = subprocess.run(["./zig-out/fastbc"], capture_output=True, text=True, check=True)
    rows = list(csv.DictReader(result.stderr.splitlines()))
    assert len(rows) == 9
    if trial == 0:
        continue
    for row in rows:
        plan, execute = int(row["plan_us"]), int(row["execute_us"])
        key = tuple(row[k] for k in list(row)[:6])
        groups.setdefault(key, []).append((plan, execute, plan + execute))

print("delay_ms,mode,blocks,attempts,accepted,levels,plan_us,execute_us,total_us")
for key, values in groups.items():
    assert len(values) == 10
    print(*key, *map(statistics.median, zip(*values)), sep=",")
