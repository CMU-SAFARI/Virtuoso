#!/usr/bin/env python3
"""Collect every BOOM simulation log into one CSV: data/boom_results.csv

One row per simulation. 'speedup' is baseline_cycles / cycles, where the baseline is the
run with the conventional allocator and the engine off on the same core, dataset, kernel,
utilisation and walker count.
"""
import csv, glob, os, re

R = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(os.path.dirname(R), "data", "boom_results.csv")

# variant -> (speculation target, when, fetch path, tiers, note)
VAR = {
    "base":            ("none", "-", "-", "-", "conventional allocator, engine off"),
    "l1":              ("data+PTE", "TLB miss", "L1", 3, ""),
    "l2":              ("data+PTE", "TLB miss", "L2", 3, ""),
    "l2data":          ("data", "TLB miss", "L2", 3, ""),
    "l2pte":           ("PTE", "TLB miss", "L2", 3, ""),
    "l2t1":            ("data+PTE", "TLB miss", "L2", 1, ""),
    "l2f":             ("data+PTE", "TLB miss", "L2", 3, "filter threshold 64/256 (default)"),
    "l2f32":           ("data+PTE", "TLB miss", "L2", 3, "filter threshold 32/256"),
    "l2f128":          ("data+PTE", "TLB miss", "L2", 3, "filter threshold 128/256"),
}
# directory -> (experiment, core, default dataset, note)
DIRS = {
    "logs": ("final", "Mega BOOM, 16 miss slots", "8GB span (nodes spread over cache lines)", ""),
}
DS = {}

def parse(path):
    txt = open(path, errors="replace").read()
    r = {}
    for pat in (r"RESULT (.*)", r"REVELATOR_STATS (.*)", r"REVELATOR_EARLY (.*)", r"REVELATOR_WALKERS (.*)"):
        m = re.search(pat, txt)
        if m:
            r.update(dict(kv.split("=", 1) for kv in m.group(1).split() if "=" in kv))
    m = re.search(r"^exit=(\d+)", txt, re.M)
    r["status"] = "ok" if (m and m.group(1) == "0" and "cycles" in r) else ("failed" if m else "unfinished")
    return r

def num(r, k):
    v = r.get(k, "")
    return int(v) if v.isdigit() else None

rows = []
for d, (exp, core, dataset, dnote) in DIRS.items():
    for f in sorted(glob.glob(os.path.join(R, d, "*.log"))):
        label = os.path.basename(f)[:-4]
        m = re.match(r"^(?:(s\d\d)_)?([a-z]+\d?)_(?:u(\d+)_)?(?:w(\d)_)?(?:u(\d+)_)?([a-z0-9-]+)$", label)
        if not m or m.group(6) not in VAR:
            continue
        ds, kernel, u1, w, u2, var = m.groups()
        util = u1 or u2 or "20"
        r = parse(f)
        if w is None:
            walkers, wcore = "1 (stock, shared)", core
        elif w == "0":
            walkers, wcore = "1 (stock, shared)", core + ", 1 walker, fast hit"
        else:
            walkers, wcore = w, (core if "pool" in core else core + ", walker pool")
        tgt, when, path, tiers, vnote = VAR[var]
        n, cyc = num(r, "n"), num(r, "cycles")
        walks = num(r, "pool_walks") or num(r, "mon_walks") or num(r, "walks")
        wcyc = num(r, "pool_walker_cycles") or num(r, "mon_walk_cycles")
        sw = num(r, "walks")
        rows.append({
            "experiment": exp, "core": wcore, "dataset": dataset or DS.get(ds, ds), "kernel": kernel,
            "utilisation_pct": int(util), "walkers": walkers, "variant": var,
            "speculation": tgt, "speculate_at": when, "fetch_path": path, "tiers": tiers,
            "accesses": n, "cycles": cyc,
            "cycles_per_access": round(cyc / n, 1) if n and cyc else "",
            "instructions": num(r, "insts"),
            "baseline_cycles": "", "speedup": "",
            "walks": walks, "cycles_per_walk": round(wcyc / walks, 1) if walks and wcyc else "",
            "spec_data_fetches": num(r, "data_issued"), "spec_pte_fetches": num(r, "pte_issued"),
            "early_fetches": num(r, "issued"),
            "data_coverage_pct": round(100 * num(r, "data_covered") / sw, 1) if sw and num(r, "data_covered") is not None else "",
            "tiers_enabled_at_end": r.get("tier_en", ""), "status": r["status"], "note": "; ".join(x for x in (dnote, vnote) if x),
            "log": os.path.join("boom", d, label + ".log"),
            "_key": (d, ds, kernel, util, w),
        })

base = {r["_key"]: r["cycles"] for r in rows if r["variant"] == "base" and r["status"] == "ok"}
for r in rows:
    b = base.get(r["_key"])
    if b is None and r["_key"][0] == "logs":   # utilisation sweep baselines exist only at some walker counts
        b = None
    if b and r["status"] == "ok":
        r["baseline_cycles"] = b
        r["speedup"] = round(b / r["cycles"], 3)
    del r["_key"]
    for k, v in r.items():
        if v is None:
            r[k] = ""

rows.sort(key=lambda r: (r["experiment"], r["dataset"], r["kernel"], r["utilisation_pct"], r["walkers"], r["variant"]))
os.makedirs(os.path.dirname(OUT), exist_ok=True)
with open(OUT, "w", newline="") as fh:
    w = csv.DictWriter(fh, fieldnames=list(rows[0].keys()))
    w.writeheader()
    w.writerows(rows)
print(f"{len(rows)} rows -> {os.path.relpath(OUT)}; ok={sum(r['status'] == 'ok' for r in rows)} "
      f"unfinished={sum(r['status'] == 'unfinished' for r in rows)} failed={sum(r['status'] == 'failed' for r in rows)}")
