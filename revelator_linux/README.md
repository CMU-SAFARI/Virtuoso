# Revelator — Linux prototype

Linux kernel prototype of the operating-system side of **Revelator**: hash-based
placement of anonymous pages. On an anonymous page fault the kernel hashes the
faulting virtual address to pick the physical frame, so that hardware can later
predict a page's physical location from its virtual address. If the predicted
frame is not free, the kernel falls back to the regular buddy allocator.

This repository contains:

- a patch against **Linux 6.10.8** that adds the Revelator allocator, plus a
  port of the SpOT contiguity-aware allocator as a comparison point, and a
  per-fault latency logger;
- scripts that build six kernel variants, boot each one under QEMU/KVM, run an
  anonymous-fault stress test in the guest, and plot the page-fault latency
  distributions.

It is a research prototype for measuring the software cost of hash-based
placement. It is **not** meant for production use (see
[Limitations](#limitations)).

It is part of the Revelator artifact; the paper, the simulation artifact and
the design documentation are described in the
[repository README](../README.md).

## Repository layout

| Path | Contents |
|---|---|
| `patches/0001-mm-revelator-and-spot-anonymous-page-placement.patch` | The kernel changes, against vanilla Linux 6.10.8 |
| `configs/base.config` | Kernel config all variants start from (x86-64, QEMU guest) |
| `scripts/setup_kernel.sh` | Downloads Linux 6.10.8 from kernel.org, verifies it, applies the patch |
| `scripts/build_kernels.sh` | Builds the kernel variants (out of tree, one build directory each) |
| `scripts/build_initramfs.sh` | Builds the guest initramfs (busybox + workloads + `init`) |
| `scripts/run_qemu.sh` | Boots one variant, runs the workload, collects the latency CSV |
| `scripts/run_all.sh` | Runs the whole pipeline end to end |
| `scripts/plot_latency_cdf.py` | Plots the latency CDFs from the CSVs |
| `workloads/stress_test.c` | Touches 512 MB of anonymous memory, one fault per 4 KB page |
| `workloads/frag_daemon.c` | Fragments physical memory before the 4 KB runs |
| `initramfs/init` | Guest init script: sets THP policy, runs the workload, exports the CSV |
| `reference_results/` | Latency CSVs from our own runs (gzip-compressed) |

## Requirements

- x86-64 Linux host with KVM (`/dev/kvm` writable). Without KVM the scripts
  fall back to emulation, which works but gives meaningless latencies.
- `qemu-system-x86_64` with virtio-9p support.
- Kernel build tools: `gcc`, `make`, `flex`, `bison`, `bc`, `libelf-dev`,
  `libssl-dev`, `cpio`. The patch was developed and tested with GCC 11.4.
- A statically linked `busybox` (Debian/Ubuntu: `busybox-static`).
- For plotting: Python 3 with `numpy`, `pandas` and `matplotlib`.
- About 15 GB of free disk space for the kernel tree and six build directories.

## Quick start

```bash
./scripts/run_all.sh
```

This fetches and patches the kernel, builds everything, runs the six variants
and writes `results/<variant>.csv` plus
`results/anon_fault_latency_cdf_two_panel.{png,pdf}`.

The individual steps:

```bash
./scripts/setup_kernel.sh            # linux-6.10.8/ = vanilla + patch
./scripts/build_initramfs.sh         # out/initramfs.cpio.gz
./scripts/build_kernels.sh           # out/bzImage-<variant>, all six
./scripts/run_qemu.sh revelator_4k   # results/revelator_4k.csv
python3 scripts/plot_latency_cdf.py  # plots from results/*.csv
```

`build_kernels.sh` also accepts a list of variants, e.g.
`./scripts/build_kernels.sh buddy_4k revelator_4k`. To build the Revelator
variants with more than one hash candidate:

```bash
REVELATOR_NR_HASHES=3 ./scripts/build_kernels.sh revelator_4k revelator_thp
```

Generated files go under the repository root by default. Set
`REVELATOR_WORKDIR=/some/local/dir` to put the kernel tree, images, logs and
results elsewhere (useful if the checkout is on a network file system).

To plot our reference results instead of your own:

```bash
python3 scripts/plot_latency_cdf.py reference_results
```

## Kernel variants

| Variant | Allocator | Kernel options | THP |
|---|---|---|---|
| `buddy_4k` | stock buddy | — | compiled out |
| `buddy_thp` | stock buddy | — | `always` |
| `revelator_4k` | Revelator, hashed 4 KB frames | `CONFIG_REVELATOR_ALLOC` | compiled out |
| `revelator_thp` | Revelator, hashed 2 MB then 4 KB frames | `CONFIG_REVELATOR_ALLOC` | `always` |
| `spot_4k` | SpOT contiguity-aware | `CONFIG_SPOT_ALLOC` | compiled out |
| `spot_thp` | SpOT contiguity-aware | `CONFIG_SPOT_ALLOC` | `always` |

All six are built from the same patched tree; they differ only in these config
options. The guest runs with 2 GB of memory and 2 vCPUs (override with
`QEMU_MEM_MB` and `QEMU_SMP`). Fault latencies inside a guest depend strongly on
how the host backs guest memory; pass `QEMU_EXTRA_ARGS="-mem-prealloc"` to
take host-side first-touch faults out of the measurement. For the 4 KB variants, `frag_daemon` first
fragments about 256 MB of memory in a checkerboard pattern and stays resident.

## How the kernel side works

**Passing the virtual address down.** The buddy allocator normally does not
know which virtual address a page is for. The patch adds two arguments, `vaddr`
and `is_anonymous`, to the allocation chain from `vma_alloc_folio()` down to
`__alloc_pages_noprof()`. Only anonymous-fault paths (`do_anonymous_page()` and
the anonymous THP fault) pass `is_anonymous = true`; every other caller passes
`0, false` and behaves as before.

**Revelator placement** (`CONFIG_REVELATOR_ALLOC`, in `mm/page_alloc.c`). For
an anonymous fault, `__alloc_pages_noprof()` hashes the virtual address with
CityHash64 and a per-boot random seed and folds the result into a candidate
page frame number. If that frame is free it is removed from the buddy free
lists with `take_page_off_buddy()` and returned; otherwise the normal buddy
path runs. `CONFIG_REVELATOR_NR_HASHES` (default 1) sets how many
independently seeded candidates are tried before falling back. With THP enabled, a 2 MB-aligned candidate is tried first for
PMD-order faults.

**O(1) free-page lookup.** `take_page_off_buddy()` and `is_free_buddy_page()`
normally scan all orders to find the free block containing a page. The patch
stores the head frame number in `page->private` of every tail page of a free
block, so both become constant-time. Because `page->private` of a page that is
in use belongs to its owner, the stored value is only trusted after checking
that it names a free block that really spans the page.

**SpOT** (`CONFIG_SPOT_ALLOC`). A simplified port of contiguity-aware paging:
each address space gets one virtual-to-physical offset, anchored at a large
free block on its first anonymous fault, and later faults ask for the frame at
`vaddr - offset`.

**Latency logger** (`mm/memory.c`). Every exit path of `do_anonymous_page()`,
and the anonymous THP fault, records the fault's latency and metadata into a
ring buffer of one million entries. The buffer is exported as CSV through
debugfs at `/sys/kernel/debug/revelator/anon_faults_csv`. Only faults of a task
named `stress_test` are recorded.

### CSV columns

`seq, latency_ns, start_ns, end_ns, pid, tid, comm, cpu, addr, vma_start,
vma_end, vma_flags, write_fault, ret, zero_page_used, folio_order, pfn`

`latency_ns` is measured with `local_clock()` around the fault handler.
`folio_order` is 0 for 4 KB and 9 for 2 MB faults; `pfn` is the frame that was
mapped (not recorded for THP faults).

## Limitations

This is prototype code written to take measurements, and it cuts corners:

- **Hash-placed pages are not returned to the allocator.** They carry an extra
  reference, so memory obtained through the hashed path stays allocated after
  the owning process exits.

- **x86-64 only, tested only as a QEMU/KVM guest** with 2 GB of memory. The
  signature changes touch a few other architectures' headers so the tree stays
  consistent, but those were never compiled.
- **The hash range is hard-coded.** Candidates are limited to a 33-bit physical
  address and wrapped into the first 48 memory sections (6 GB of frame
  numbers). Larger machines need these constants changed.
- **One hash candidate by default.** The allocator can probe up to eight
  independently seeded candidates per allocation
  (`CONFIG_REVELATOR_NR_HASHES`), but the default, and the setting behind the
  reference results, is one.
- **The logger filters on the task name** `stress_test` and allocates its ring
  buffer (about 120 MB) at boot in every variant.
- **The tail encoding costs time in every variant**, including the buddy
  baselines: setting and clearing it is linear in the block size on each free
  list insertion and removal.
- **Counters and seed initialisation are not synchronised.** They are only
  meant for coarse debugging.
- **SpOT is simplified**: one offset per address space, kept in a small
  direct-mapped table, with no offset re-anchoring.

## License

The kernel patch is a derivative work of the Linux kernel and is licensed under
**GPL-2.0-only**, as are the scripts and workloads in this repository (see
`LICENSE`).

`mm/city.c` and `include/linux/city.h`, added by the patch, are a C port of
Google's CityHash by Alexander Nusov and keep their original MIT license (the
license text is at the top of both files).

## Acknowledgements

- [CityHash](https://github.com/google/cityhash) by Geoff Pike and Jyrki
  Alakuijala; C port by Alexander Nusov.
- The SpOT comparison point follows the contiguity-aware paging design of
  Alverti et al., "Enhancing and Exploiting Contiguity for Fast Memory
  Virtualization" (ISCA 2020).
