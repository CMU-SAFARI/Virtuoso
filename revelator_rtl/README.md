# Revelator: RTL proof-of-concept

A proof-of-concept of **Revelator** (hash-based speculative address translation,
[arXiv:2508.02007](https://arxiv.org/abs/2508.02007)) in synthesisable SystemVerilog, evaluated two ways:

1. **Standalone**: a small MMU model (TLB, page-walk caches, walker, speculation engine) driven by a
   C++ testbench that plays the role of the OS, the caches and DRAM.
2. **In a real core**: the engine integrated into the out-of-order **BOOM v3** core (Chipyard 1.13.0)
   and simulated cycle-accurately with Verilator on bare-metal kernels.

This is a research prototype written to check that the mechanism works in RTL and to see how it
interacts with a real core. Read [Limitations](#limitations) before quoting anything.

## How this relates to the rest of the branch

- **It is separate from the Sniper + MimicOS artifact.** The paper's performance evaluation is the
  simulation flow in [`experiments/ae/`](../experiments/ae/README.md). Nothing here is needed for it,
  and nothing here reproduces its figures. The numbers below come from different workloads, a
  different core and a different memory system, and are not comparable with the paper's.
- **It is not the paper's RTL.** The Chisel implementation and synthesis flow used for the paper's
  area and power numbers are not in this branch (see [`docs/revelator.md`](../docs/revelator.md)).
  This directory is an independent SystemVerilog implementation written afterwards; it has not been
  synthesised.
- **The hash differs in detail from the simulator's.** The Sniper engines call `CityHash64` on the
  8-byte address; this RTL implements CityHash64's 16-byte path over `{VPN, PID, seed}` so that tiers
  and processes get independent placements from one hash unit design. Allocator and engine agree
  with each other within each flow, which is all the mechanism needs.

## The mechanism, as implemented

- **OS side (emulated on the host).** A data page is placed at frame `CityHash64(VPN, PID, seed_i) mod pool`
  for the first free tier `i` in 1..3, and falls back to a conventional allocator otherwise. A leaf
  page-table frame gets one attempt at `CityHash64(VPN >> 9, PID, PT_SEED)`.
- **Hardware side.** On a TLB miss the engine recomputes the hashes (3-stage pipelined hash, one unit
  per tier plus one for the page table) and fetches the candidate data lines and the candidate
  leaf-PTE line while the page-table walk is still running. The walk remains authoritative: a wrong
  guess only costs a wasted fetch.
- **Speculation-degree filter.** Per tier, the engine counts how often that tier was the correct one
  over 256 resolved walks; a tier below the threshold (default 25%) is not speculated on in the next
  epoch.

## How it was built: a quick walkthrough

The order below is the order things were actually built, including the detours. The code carries
short notes tagged `@kanellok` at the places where a decision was made or an idea is still open;
`grep -rn "@kanellok" .` lists them (the ones in the BOOM changes are inside `boom/patches/boom.patch`).

1. **The hash** (`rtl/city_hash16.sv`). CityHash64's 16-byte path over `{VPN, PID, seed}`, cut into
   three pipeline stages, one multiply chain per stage. The same function is written again in C++
   (`tb/tb_main.cpp`) and Python (`boom/bench/mkimg.py`) for the allocator side.
2. **The engine** (`rtl/spec_engine.sv`). When a walk starts it hashes the VPN once per tier and once
   for the leaf page-table frame, hands the candidate addresses to a fetch port one per cycle, and
   when the walk resolves compares the true frame with its guesses. That comparison feeds the
   speculation-degree filter and, in the standalone model, cancels wrong fetches still in flight.
3. **A standalone MMU around it** (`rtl/revelator_mmu.sv`, `tlb.sv`, `pwc.sv`, `tb/tb_main.cpp`). A TLB,
   page-walk caches and a 4-level walker in RTL; the testbench plays OS, caches and DRAM. This was the
   first end-to-end check that hash placement plus speculation shortens a TLB miss.
4. **Into BOOM, the obvious way.** The data TLB exports "walk started / walk resolved" to the engine,
   and the engine's fetches enter the data cache through its existing prefetch path. On the 3-wide
   core with four miss slots this made things slower: every guess occupied a slot until its line
   arrived.
5. **More miss slots, bigger core, host-built memory images.** A 4-wide core with 16 miss slots, and
   page tables built on the host (`mkimg.py`) instead of inside the simulation, which had been taking
   most of the simulated time. Still almost no speedup: BOOM's single blocking walker was busy 95-98%
   of the time, so walks queued and speculation at walk start came too late.
6. **Speculate at the TLB miss, not at the walk** (`rtl/spec_early.sv`). A second, stateless front end
   that hashes every missing VPN the moment the TLB reports it. First real gains on BOOM, mostly from
   fetching the leaf PTE early.
7. **A pool of walkers** (`WalkPool` in `walkpool.scala`). Walks start at miss detection and up to
   eight run at once, each reading page-table entries from the L2 over its own bus port. This is the
   baseline a modern core deserves, and it is applied to baseline and Revelator alike.
8. **Two benchmark bugs found on the way.** Every node sat at offset 0 of its page, so all data
   misses fell into one L1 set, which BOOM serves one at a time; the "parallel" kernels were serial.
   The kernels now spread nodes over cache lines. (An integer divide in the address computation was
   also removed; it turned out not to matter.)
9. **Guesses go to the L2** (`RevL2Fetcher` in `walkpool.scala`). The same one-miss-per-set rule hits
   Revelator itself, because all candidates of an access share the page offset. Sending speculative
   fetches straight to the L2 avoids it and frees the L1 miss slots.
10. **Turning the filter up.** With many walkers, tiers 2 and 3 cost more traffic than they save. The
    filter threshold became a run-time knob with a 25% default, which on this dataset keeps tier 1 only.

## Layout

| path | contents |
|---|---|
| `rtl/` | `city_hash16.sv`, `spec_engine.sv` (walk-start engine + filter), `spec_early.sv` (TLB-miss-time engine), and the standalone MMU (`revelator_mmu.sv`, `tlb.sv`, `pwc.sv`) |
| `tb/`, `scripts/`, `Makefile` | standalone testbench and its benchmark matrix |
| `data/standalone/` | standalone results (`RESULTS.md`, `results.jsonl`) |
| `data/` | `boom_results.csv` (every BOOM simulation, one row each) and `boom_results.md` (summary tables) |
| `boom/patches/` | the BOOM / Rocket Chip / Chipyard changes as patches, plus `apply.sh` |
| `boom/bench/` | bare-metal kernels (`kern.c`), host-side image generator (`mkimg.py`), `build.sh` |
| `boom/run_matrix.sh`, `boom/summarize.py`, `boom/make_csv.py` | run the BOOM matrix, produce `data/boom_results.md` and the CSV |
| `boom/logs/` | raw simulator output of the 174 runs behind the tables |

## Standalone proof-of-concept

Needs Verilator 5 and Python 3. Run from this directory.

```bash
make sim
```

```bash
make results
```

The second command runs the matrix and rewrites `data/standalone/RESULTS.md`. Headline (20% pool utilisation,
three tiers, filter on): gups 1.71x, graph 1.63x, hashprobe 1.21x, hotcold 1.22x, stride 1.11x,
seq and small 1.00x. The memory system here is a model in the testbench, so these numbers show the
mechanism's potential, not what a particular core achieves.

## BOOM integration

### What was changed in the core

- **Speculation engine in the load/store unit** (`revelator.scala`, wrapping the SystemVerilog above),
  fed by the data TLB's miss signals.
- **Speculative fetch paths.** Either through the L1 data cache's prefetch path, or (`+revelator_l2=1`)
  as uncached reads straight into the L2 over a dedicated TileLink port. The second exists because
  BOOM's data cache allows one outstanding miss per L1 set, and all hash candidates of one access
  share the page offset and therefore the set.
- **Page-table walker pool** (`walkpool.scala`). Stock BOOM has one blocking walker shared by
  everything. The pool starts a walk when a TLB lookup misses and runs up to 8 walks concurrently
  (`+walkers=N`), each walker reading page-table entries from the L2 over its own port.
- **Infrastructure**: extra DRAM latency on the memory port (about 107 cycles per miss in total),
  16 L1 miss slots, a faster path for loads that hit a line still held by a miss slot.

Run-time knobs (all `+name=value` simulator arguments):

| knob | meaning | default |
|---|---|---|
| `revelator_en` | bit 0: speculate on data, bit 1: speculate on the leaf PTE | 0 (off) |
| `revelator_early` | speculate at TLB-miss detection rather than at walk start | 0 |
| `revelator_l2` | send speculative fetches to the L2 instead of the L1 miss slots | 0 |
| `revelator_tiers` | hash tiers to consider (1-3) | 3 |
| `revelator_filter` | enable the speculation-degree filter | 1 |
| `revelator_thresh` | filter threshold, hits per 256 walks | 64 (25%) |
| `walkers` | walkers of the pool in use | 8 |
| `revelator_pool_base`, `revelator_pool_mask` | first frame and size-1 of the hashed pool | 0xC0000, 0x3ffff |

### Reproducing

1. Set up Chipyard 1.13.0 following its documentation (the patches were made against the commits
   listed in `boom/patches/apply.sh`). With a recent conda, `build-setup.sh` may pick a Python that
   breaks conda-lock; pinning `python=3.10` in its `conda create` line fixes that.
2. Apply the patches:

   ```bash
   revelator_rtl/boom/patches/apply.sh /path/to/chipyard
   ```

3. Build the simulators (about 20 minutes each):

   ```bash
   cd /path/to/chipyard/sims/verilator && make CONFIG=RevelatorMegaBoomV3Config VERILATOR_THREADS=1 -j16
   ```

   ```bash
   cd /path/to/chipyard/sims/verilator && make CONFIG=RevelatorStockWalkerMegaBoomV3Config VERILATOR_THREADS=1 -j16
   ```

4. Build the memory images and kernels (about 14 GB per utilisation level):

   ```bash
   CHIPYARD=/path/to/chipyard IMG=/path/to/img revelator_rtl/boom/bench/build.sh 0 20 50
   ```

5. Run the matrix (174 single-threaded simulations in parallel; existing logs are skipped), then
   summarise:

   ```bash
   CHIPYARD=/path/to/chipyard IMG=/path/to/img revelator_rtl/boom/run_matrix.sh
   ```

   ```bash
   python3 revelator_rtl/boom/summarize.py && python3 revelator_rtl/boom/make_csv.py
   ```

### Provenance of the released logs

The 174 logs in `boom/logs/` were produced while the design was being developed, by three simulator
builds of the same source tree at different points: the stock-walker runs (`_w0_`) before the walker
pool existed, the `base`, `l1`, `l2`, `l2data`, `l2pte` and `l2t1` runs before the filter threshold
became a knob (it was fixed at 16/256, which `run_matrix.sh` now passes explicitly), and the `l2f*`
runs on the final build. Some logs therefore name simulator configurations that were later merged
into the two released ones. Five
configurations were re-run on the two released builds as a check (four on the walker-pool build, one
on the stock-walker build) and reproduced the logged cycle counts exactly; the remaining logs were
not re-run.

### Workloads

Bare-metal M-mode programs that run their measured loop with `MPRV` set, so data accesses are
translated through Sv39 page tables built on the host by `mkimg.py` and loaded with the program.
The dataset is 49,152 4 KB pages scattered over 8 GB of virtual address space, backed by a 1 GB
physical pool of which 0%, 20% or 50% is occupied by random background allocations beforehand.

| kernel | pattern |
|---|---|
| `gups`, `update` | independent random reads / read-modify-writes |
| `hashjoin` | independent probes, each a 3-node dependent chain |
| `chase1`, `chase2`, `chase4` | 1, 2 or 4 independent linked lists walked in lock-step, one node per page |

### Results

Full tables are in [`data/boom_results.md`](data/boom_results.md). Mega BOOM, 20% utilisation, early data+PTE
speculation, three tiers available, filter at 25%, speculative fetches to the L2. Speedup is over the
same core with the same number of walkers, conventional allocation and the engine off.

| kernel | 1 walker | 2 | 4 | 8 |
|---|---|---|---|---|
| gups | 1.67x | 1.34x | 1.22x | 1.22x |
| update | 1.58x | 1.23x | 1.10x | 1.13x |
| hashjoin | 1.69x | 1.43x | 1.23x | 1.21x |
| chase1 | 1.50x | 1.50x | 1.50x | 1.50x |
| chase2 | 1.44x | 1.45x | 1.45x | 1.45x |
| chase4 | 1.66x | 1.33x | 1.29x | 1.29x |

What the BOOM experiments show:

- **Dependent accesses gain at any walker count.** A pointer chase pays translation and then data
  serially; speculation overlaps them (chase1 1.50x, chase2 1.45x).
- **Independent accesses gain less as walkers are added.** With enough walkers the baseline already
  overlaps the walks and the data fetches of different accesses, so the remaining benefit is the
  per-access latency inside a limited instruction window.
- **The filter matters.** With all three tiers enabled the independent kernels lose most of their
  gain at 4 or more walkers (gups 1.06x, update 0.99x at 4 walkers); with the filter at 25% only
  tier 1 stays on and those become 1.22x and 1.10x.
- **Things a real core imposes that a model does not.** BOOM's data cache allows one outstanding
  miss per L1 set, and every hash candidate of an access shares the page offset and therefore the
  set, so candidates fetched through the L1 queue behind each other and can delay the real access.
  A single blocking page-table walker hides most of the benefit behind walk queueing. Both had to be
  addressed (L2 fetch path, walker pool) before the mechanism's effect was visible.
- **Where it stops helping.** At 50% utilisation with 4 walkers the independent kernels are at
  break-even even with the filter (gups 1.04x, update 1.00x), and below it without (0.95x, 0.91x).
  There tier 1 is right only 39% of the time. The filter judges accuracy only; it does not take
  into account how much parallelism the baseline already has.

## Limitations

- **Evidence.** One run per configuration, 4,000 accesses per run, no warm-up phase excluded, no
  confidence intervals. Synthetic kernels only.
- **No operating system.** Allocation is emulated on the host with uniformly random background
  occupancy. No fragmentation behaviour, no huge pages, no virtualisation, no NUMA, no page-table
  updates or TLB shootdowns while running.
- **No synthesis.** Area, power and timing of the engine were not measured.
- **Wrong speculative fetches are not cancelled** in BOOM; they complete and occupy bus and cache
  capacity. The standalone model does cancel them.
- **The filter is simpler than a production one**: a fixed accuracy threshold per tier, and the
  leaf-PTE speculation is not filtered in BOOM because the true page-table frame is not exposed to
  the engine there.
- **The walker pool is experiment infrastructure**, not a complete design: it does not flush on
  `sfence.vma`, its walkers bypass the L1 data cache, and the bus adapters do no PMP or error
  handling.
- **Core changes beyond Revelator** (walker pool, 16 miss slots, fast hit path, extra DRAM latency)
  are applied to baseline and Revelator alike, but they make this core different from stock BOOM.
- **The hash** follows CityHash64's 16-byte path and was checked against the reference source by
  inspection, not against its test vectors.

## Licence

Released under the MIT licence with the rest of Virtuoso. Third-party notices (CityHash, and the
Chipyard / BOOM / Rocket Chip code that the patches modify) are in [`THIRD_PARTY.md`](THIRD_PARTY.md).
