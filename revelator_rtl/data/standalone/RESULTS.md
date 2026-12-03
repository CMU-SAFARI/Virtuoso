# Revelator PoC - microbenchmark results

200000 measured accesses per run after 20000 warm-up accesses; one seed per configuration.

## 1. Baseline vs Revelator (20% memory utilisation, 3 tiers, degree filter on)

| bench | TLB miss rate | base cyc/access | Revelator cyc/access | speedup | coverage | accuracy | extra DRAM fetches |
|---|---|---|---|---|---|---|---|
| gups | 99.8% | 390.1 | 228.3 | 1.71x | 95.1% | 45.9% | 69.9% |
| graph | 50.0% | 211.7 | 129.8 | 1.63x | 95.4% | 47.0% | 63.1% |
| hashprobe | 26.1% | 253.8 | 209.6 | 1.21x | 95.2% | 48.0% | 25.7% |
| hotcold | 31.3% | 207.3 | 169.5 | 1.22x | 95.8% | 47.5% | 41.2% |
| stride | 100.0% | 232.9 | 209.1 | 1.11x | 79.4% | 69.8% | 30.5% |
| seq | 1.6% | 203.5 | 203.1 | 1.00x | 81.2% | 72.2% | 0.5% |
| small | 0.0% | 119.5 | 119.3 | 1.00x | - | - | -0.2% |

coverage = TLB misses for which a correct data candidate was fetched; accuracy = correct candidates / issued data candidates.

## 2. GUPS speedup over baseline vs memory utilisation and tier count

| utilisation | 1 tier | 2 tiers | 3 tiers | 3 tiers, no filter | tiers enabled by filter (3-tier run) | pages hash-allocated (3 tiers) |
|---|---|---|---|---|---|---|
| 0% | 1.74x | 1.74x | 1.74x | 1.78x | 1 | 100.0% |
| 20% | 1.51x | 1.71x | 1.71x | 1.76x | 2 | 98.8% |
| 40% | 1.33x | 1.55x | 1.67x | 1.67x | 3 | 92.3% |
| 60% | 1.19x | 1.36x | 1.48x | 1.48x | 3 | 75.5% |
| 80% | 1.08x | 1.16x | 1.23x | 1.23x | 3 | 43.9% |

## 3. Ablation and no-OS-support check (GUPS, 20% utilisation)

| configuration | cyc/access | speedup vs baseline | spec fetches issued / TLB miss | invalidations / TLB miss |
|---|---|---|---|---|
| baseline | 390.1 | 1.00x | 0.00 | 0.00 |
| Revelator (data + PTE) | 228.3 | 1.71x | 3.05 | 1.31 |
| data speculation only | 231.0 | 1.69x | 2.07 | 1.12 |
| PTE speculation only | 387.5 | 1.01x | 0.98 | 0.20 |
| conventional allocator, speculation on, filter on | 390.1 | 1.00x | 0.00 | 0.00 |
| conventional allocator, speculation on, filter off | 390.2 | 1.00x | 3.98 | 3.98 |

Mis-speculated fetches cancelled before the line arrived (GUPS, Revelator): 47.5%.
