#!/usr/bin/env python3
"""Run the Revelator PoC microbenchmark matrix in parallel and write data/standalone/RESULTS.md."""
import json, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SIM = os.path.join(ROOT, "obj_dir", "Vrevelator_mmu")
N, WARM = 200000, 20000
BENCHES = ["gups", "graph", "hashprobe", "hotcold", "stride", "seq", "small"]
UTILS = [0.0, 0.2, 0.4, 0.6, 0.8]

def cfg(label, bench, util=0.2, tiers=3, data=1, pte=1, filt=1, hash_alloc=1):
    return dict(label=label, bench=bench, util=util, tiers=tiers, data=data, pte=pte,
                filt=filt, hash_alloc=hash_alloc)

def base(bench, util=0.2):
    return cfg("base", bench, util, 3, 0, 0, 0, 0)

runs = []
for b in BENCHES:                                   # 1. main comparison
    runs += [base(b), cfg("rev", b)]
for u in UTILS:                                     # 2. utilisation x tiers sweep (gups)
    if u != 0.2: runs.append(base("gups", u))
    for t in (1, 2, 3):
        if not (u == 0.2 and t == 3): runs.append(cfg(f"rev-t{t}", "gups", u, t))
    runs.append(cfg("rev-t3-nofilter", "gups", u, 3, filt=0))
runs += [cfg("rev-data-only", "gups", pte=0), cfg("rev-pte-only", "gups", data=0)]  # 3. ablation
runs += [cfg("legacy-alloc-filter", "gups", hash_alloc=0),                          # 4. no OS support
         cfg("legacy-alloc-nofilter", "gups", hash_alloc=0, filt=0)]

def run(c):
    cmd = [SIM, "--label", c["label"], "--bench", c["bench"], "--util", str(c["util"]),
           "--tiers", str(c["tiers"]), "--spec-data", str(c["data"]), "--spec-pte", str(c["pte"]),
           "--filter", str(c["filt"]), "--hash-alloc", str(c["hash_alloc"]),
           "--n", str(N), "--warm", str(WARM)]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        sys.exit(f"FAILED {cmd}: {p.stderr}")
    return json.loads(p.stdout)

with ThreadPoolExecutor(max_workers=min(48, os.cpu_count())) as ex:
    res = list(ex.map(run, runs))

os.makedirs(os.path.join(ROOT, "data", "standalone"), exist_ok=True)
with open(os.path.join(ROOT, "data", "standalone", "results.jsonl"), "w") as f:
    for r in res: f.write(json.dumps(r) + "\n")

def find(label, bench, util=0.2):
    return next(r for r in res if r["label"] == label and r["bench"] == bench and abs(r["util"] - util) < 1e-9)

def pct(a, b): return f"{100.0 * a / b:.1f}%" if b else "-"

out = ["# Revelator PoC - microbenchmark results", "",
       f"{N} measured accesses per run after {WARM} warm-up accesses; one seed per configuration.", "",
       "## 1. Baseline vs Revelator (20% memory utilisation, 3 tiers, degree filter on)", "",
       "| bench | TLB miss rate | base cyc/access | Revelator cyc/access | speedup | coverage | accuracy | extra DRAM fetches |",
       "|---|---|---|---|---|---|---|---|"]
for b in BENCHES:
    x, y = find("base", b), find("rev", b)
    acc = n = x["tlb_hits"] + x["tlb_misses"]
    out.append(f"| {b} | {pct(x['tlb_misses'], n)} | {x['cpa']:.1f} | {y['cpa']:.1f} | "
               f"{x['cpa'] / y['cpa']:.2f}x | {pct(y['data_covered'], y['walks'])} | "
               f"{pct(y['data_covered'], y['data_issued'])} | "
               f"{pct(y['dram_demand'] + y['dram_spec'] - x['dram_demand'], x['dram_demand'])} |")
out += ["", "coverage = TLB misses for which a correct data candidate was fetched; "
        "accuracy = correct candidates / issued data candidates.", "",
        "## 2. GUPS speedup over baseline vs memory utilisation and tier count", "",
        "| utilisation | 1 tier | 2 tiers | 3 tiers | 3 tiers, no filter | tiers enabled by filter (3-tier run) | pages hash-allocated (3 tiers) |",
        "|---|---|---|---|---|---|---|"]
for u in UTILS:
    b = find("base", "gups", u)
    row = [f"{int(u * 100)}%"]
    for lab in ("rev-t1", "rev-t2", "rev-t3", "rev-t3-nofilter"):
        r = find("rev" if (lab == "rev-t3" and u == 0.2) else lab, "gups", u)
        row.append(f"{b['cpa'] / r['cpa']:.2f}x")
    r3 = find("rev" if u == 0.2 else "rev-t3", "gups", u)
    row.append(str(bin(r3["tier_en"]).count("1")))
    row.append(pct(r3["os_t1"] + r3["os_t2"] + r3["os_t3"], r3["os_pages"]))
    out.append("| " + " | ".join(row) + " |")
b = find("base", "gups")
out += ["", "## 3. Ablation and no-OS-support check (GUPS, 20% utilisation)", "",
        "| configuration | cyc/access | speedup vs baseline | spec fetches issued / TLB miss | invalidations / TLB miss |",
        "|---|---|---|---|---|"]
for lab, name in (("base", "baseline"), ("rev", "Revelator (data + PTE)"), ("rev-data-only", "data speculation only"),
                  ("rev-pte-only", "PTE speculation only"),
                  ("legacy-alloc-filter", "conventional allocator, speculation on, filter on"),
                  ("legacy-alloc-nofilter", "conventional allocator, speculation on, filter off")):
    r = find(lab, "gups")
    w = max(r["tlb_misses"], 1)
    out.append(f"| {name} | {r['cpa']:.1f} | {b['cpa'] / r['cpa']:.2f}x | "
               f"{(r['data_issued'] + r['pte_issued']) / w:.2f} | {r['inval'] / w:.2f} |")
r = find("rev", "gups")
out += ["", f"Mis-speculated fetches cancelled before the line arrived (GUPS, Revelator): "
        f"{pct(r['inval_inflight'], r['inval_inflight'] + r['inval_installed'])}.", ""]
open(os.path.join(ROOT, "data", "standalone", "RESULTS.md"), "w").write("\n".join(out))
print("\n".join(out))
