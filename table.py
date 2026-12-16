#!/usr/bin/env python3
"""table.py <results dir>: median packet rate and CPU 2 cycles per packet of each test and variant, from bench-results.tsv.

CPU 2 runs netperf and vethB1's NAPI, with the XDP program, so its cycles per packet are the cost of sending one
datagram through the veth pair. Cycles = Busy% x Bzy_MHz from turbostat, over the same 15 s as the rate."""
import csv, statistics, sys
from collections import defaultdict

rows = defaultdict(list)
with open(f"{sys.argv[1]}/bench-results.tsv") as f:
    for r in csv.DictReader((l for l in f if not l.startswith("#")), delimiter="\t"):
        x = dict(kv.split("=", 1) for kv in r["extra"].split())
        pps = float(r["value"])
        rows[r["test"], r["variant"]].append((pps, float(x["cpu2_busy"]) / 100 * float(x["cpu2_mhz"]) * 1e6 / pps))

print("| Test | Datagram | v4 kpps | series kpps | Change | v4 cycles/pkt | series cycles/pkt | Change |")
print("|---|---|---|---|---|---|---|---|")
for test in sorted({t for t, _ in rows}, key=lambda t: (t.split("-")[0] != "pass", int(t.split("-")[1]))):
    a, b = rows[test, "v4"], rows[test, "series"]
    pa, pb = (statistics.median(p for p, _ in v) for v in (a, b))
    ca, cb = (statistics.median(c for _, c in v) for v in (a, b))
    span = lambda v: f"{min(p for p, _ in v) / 1e3:.0f}-{max(p for p, _ in v) / 1e3:.0f}"
    name, size = test.split("-")
    print(f"| XDP_{name.upper()} | {size} B | {pa / 1e3:.0f} ({span(a)}) | {pb / 1e3:.0f} ({span(b)}) | {(pb / pa - 1) * 100:+.1f}% "
          f"| {ca:,.0f} | {cb:,.0f} | {(cb / ca - 1) * 100:+.1f}% |")
print(f"\nMedian of {len(a)} rounds; kpps in parentheses: lowest-highest round.")
