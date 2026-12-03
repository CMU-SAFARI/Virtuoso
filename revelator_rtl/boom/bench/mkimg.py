#!/usr/bin/env python3
"""Host-side "OS" for the Revelator BOOM kernels.

Builds the physical-memory image of the frame pool (Sv39 page tables, pointer chains) so that no setup has to be simulated in RTL. The pool is linked into the
benchmark ELF at POOL_BASE and loaded by the simulator's +loadmem.

Data pages  : tiered hash allocation  PPN = pool_base + (CityHash(vpn, pid, seed_i) & mask)
Leaf PT     : single-attempt hash     PPN = pool_base + (CityHash(vpn >> 9, pid, PT_SEED) & mask)
Fallback    : random free frame ("conventional" allocator, unpredictable)
"""
import argparse, json, random, struct

M64 = (1 << 64) - 1
K2 = 0x9ae16a3b2f90404f
MUL = (K2 + 32) & M64
PT_SEED = 0x50545054
PID = 42

def rotr(x, s): return ((x >> s) | (x << (64 - s))) & M64

def city16(w0, w1):  # must match rtl/city_hash16.sv
    a = (w0 + K2) & M64
    c = (rotr(w1, 37) * MUL + a) & M64
    d = ((rotr(a, 25) + w1) * MUL) & M64
    x = ((c ^ d) * MUL) & M64; x ^= x >> 47
    y = ((d ^ x) * MUL) & M64; y ^= y >> 47
    return (y * MUL) & M64

ap = argparse.ArgumentParser()
ap.add_argument("--out", required=True)
ap.add_argument("--hash-alloc", type=int, default=1)
ap.add_argument("--tiers", type=int, default=3)
ap.add_argument("--util", type=int, default=20, help="background pool utilisation in percent")
ap.add_argument("--npages", type=int, default=49152)
ap.add_argument("--span-log2", type=int, default=21, help="log2 of the VA span in 4KB pages (21 = 8GB)")
ap.add_argument("--pool-base", type=lambda x: int(x, 0), default=0xC0000000)
ap.add_argument("--pool-frames", type=int, default=262144)
ap.add_argument("--seed", type=int, default=1)
a = ap.parse_args()

rng = random.Random(a.seed)
NF, MASK = a.pool_frames, a.pool_frames - 1
BASE_PPN = a.pool_base >> 12
VPN_BASE = 64 << 18              # VA 0x10_0000_0000
MULT = 0x9E3779B1                # odd -> page index -> vpn is injective within the span
SPAN = 1 << a.span_log2
V, LEAF = 1, 1 | 2 | 4 | 0x40 | 0x80     # V ; V R W A D

img = bytearray(NF << 12)
used = bytearray(NF)
used[0] = 1                                               # frame 0 = root page table
if a.util:
    for f in range(1, NF):
        if rng.random() * 100 < a.util: used[f] = 1
stats = dict(data=0, t=[0] * a.tiers, pt=0, pt_hash=0, l1=0)

def hframe(key, seed): return city16(key, (PID << 48) | seed) & MASK
def conv():
    while True:
        f = rng.randrange(NF)
        if not used[f]:
            used[f] = 1
            return f
def alloc_data(vpn):
    stats["data"] += 1
    if a.hash_alloc:
        for i in range(a.tiers):
            f = hframe(vpn, i + 1)
            if not used[f]:
                used[f] = 1; stats["t"][i] += 1
                return f
    return conv()
def alloc_leaf_pt(vpn):
    stats["pt"] += 1
    if a.hash_alloc:
        f = hframe(vpn >> 9, PT_SEED)
        if not used[f]:
            used[f] = 1; stats["pt_hash"] += 1
            return f
    return conv()
def rd(frame, idx): return struct.unpack_from("<Q", img, (frame << 12) + idx * 8)[0]
def wr(frame, idx, v): struct.pack_into("<Q", img, (frame << 12) + idx * 8, v)
def pte(frame, bits): return ((BASE_PPN + frame) << 10) | bits
def pte_frame(e): return (e >> 10) - BASE_PPN

def map_page(vpn):
    e = rd(0, (vpn >> 18) & 0x1ff)
    if not e & V:
        f = conv(); stats["l1"] += 1
        wr(0, (vpn >> 18) & 0x1ff, pte(f, V)); l1 = f
    else: l1 = pte_frame(e)
    e = rd(l1, (vpn >> 9) & 0x1ff)
    if not e & V:
        f = alloc_leaf_pt(vpn)
        wr(l1, (vpn >> 9) & 0x1ff, pte(f, V)); l0 = f
    else: l0 = pte_frame(e)
    e = rd(l0, vpn & 0x1ff)
    if not e & V:
        f = alloc_data(vpn)
        wr(l0, vpn & 0x1ff, pte(f, LEAF))
        return f
    return pte_frame(e)

# identity gigapages for the 2GB of DRAM (code, stack, HTIF, and the pool itself)
wr(0, 2, ((0x80000000 >> 12) << 10) | LEAF | 8)
wr(0, 3, ((0xC0000000 >> 12) << 10) | LEAF | 8)

N = a.npages
vpn_of = [VPN_BASE + ((i * MULT) & (SPAN - 1)) for i in range(N)]
assert len(set(vpn_of)) == N
frame_of = [map_page(v) for v in vpn_of]

# Each page's node sits in a page-specific cache line (not offset 0): the L1 set is chosen by
# page-offset bits, and BOOM's data cache allows only one outstanding miss per set.
# @kanellok: idea for later -- background occupancy here is uniformly random single frames,
# which is the friendliest possible kind of "full". A real system has runs, huge pages and
# churn. Feeding this script a frame map dumped from MimicOS would make the utilisation
# sweep much more believable.
def off_of(i): return ((i * MULT) >> 7) & 0xfc0

# pointer chains: word j of every page holds the 'next' pointer for the K = 2^j chain layout;
# chain c of a K-chain layout owns pages c, c+K, c+2K, ... linked as one random cycle (Sattolo).
for j, K in enumerate((1, 2, 4)):
    m = N // K
    for c in range(K):
        perm = list(range(m))
        for x in range(m - 1, 0, -1):
            y = rng.randrange(x)
            perm[x], perm[y] = perm[y], perm[x]
        for x in range(m):
            src, dst = c + K * x, c + K * perm[x]
            wr(frame_of[src], off_of(src) // 8 + j, (vpn_of[dst] << 12) | off_of(dst))

open(a.out + ".bin", "wb").write(img)
stats.update(npages=N, span_log2=a.span_log2, util=a.util, hash_alloc=a.hash_alloc,
             frames_used=sum(used), pool_frames=NF,
             leaf_pt_frames=stats["pt"], hashed_pct=round(100 * sum(stats["t"]) / stats["data"], 1))
json.dump(stats, open(a.out + ".json", "w"))
print(json.dumps(stats))
