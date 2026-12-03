// Translation-intensive kernels for Revelator on BOOM (Sv39, bare metal).
//
// The page tables and pointer chains are pre-built on the host by mkimg.py
// and linked in at POOL_BASE, so nothing but the measured loop is simulated. The program
// runs in M-mode with mstatus.MPRV=1 / MPP=S so data accesses are translated.
//
// Dataset: NPAGES 4KB pages scattered over a 2^SPAN_LOG2-page virtual span (default
// 49152 pages over 8GB); page i lives at vpn = VPN_BASE + ((i * MULT) mod SPAN).
//
// Compile-time knobs: BENCH (gups|update|hashjoin|chase), CHAINS (1|2|4), NACC.
#include <stdint.h>
#include <stdio.h>
#include "encoding.h"
#include "util.h"

#ifndef NPAGES
#define NPAGES 49152
#endif
#ifndef SPAN_LOG2
#define SPAN_LOG2 21
#endif
#ifndef NACC
#define NACC 4000
#endif
#ifndef CHAINS
#define CHAINS 1
#endif
#ifndef BENCH
#define BENCH gups
#endif
#define POOL_BASE 0xC0000000UL            // root page table = first frame of the pool
#define VPN_BASE  (64UL << 18)
#define MULT      0x9E3779B1UL
typedef uint64_t u64;

#define PG(i) ((VPN_BASE + (((u64)(i) * MULT) & ((1UL << SPAN_LOG2) - 1))) << 12)
// random page index without an integer division: BOOM has one iterative divider (~50 cycles),
// which would cap every "parallel" kernel at one access per divide
#define RP(x) (((((x) >> 8) & 0xffffffffUL) * NPAGES) >> 32)
// @kanellok: every page keeps its node in a *different* cache line. The first version put
// everything at offset 0 -- and all data misses landed in one L1 set, which BOOM serves one
// at a time. The "parallel" kernels were secretly serial! Easy to miss, so it stays documented.
#define OFF(i) ((((u64)(i) * MULT) >> 7) & 0xfc0)   // per-page line holding the page's node (matches mkimg.py)
#define XS(x) do { x ^= x << 13; x ^= x >> 7; x ^= x << 17; } while (0)
#define RD(a) (*(volatile u64 *)(a))
#if CHAINS == 1
#define CHAIN_WORD 0
#elif CHAINS == 2
#define CHAIN_WORD 8
#else
#define CHAIN_WORD 16
#endif

// gups: independent random loads (maximum memory-level parallelism)
static u64 __attribute__((noinline)) k_gups(u64 n) {
  u64 s = 0, x = 88172645463325252UL;
  for (u64 i = 0; i < n; i++) { XS(x); s += RD(PG(RP(x)) | ((x >> 40) & 0xff8)); }
  return s;
}
// update: random read-modify-write
static u64 __attribute__((noinline)) k_update(u64 n) {
  u64 x = 88172645463325252UL;
  for (u64 i = 0; i < n; i++) { XS(x); u64 a = PG(RP(x)) | ((x >> 40) & 0xff8); RD(a) = RD(a) ^ x; }
  return x;
}
// hashjoin: independent probes, each a 3-node dependent chain (bucket head -> node -> node)
static u64 __attribute__((noinline)) k_hashjoin(u64 n) {
  u64 s = 0, x = 88172645463325252UL;
  for (u64 i = 0; i < n; i += 3) { XS(x); u64 r = RP(x); u64 p = RD(PG(r) + OFF(r)); p = RD(p); s += RD(p); }
  return s;
}
// chase: CHAINS independent linked lists walked in lock-step, one node per page
static u64 __attribute__((noinline)) k_chase(u64 n) {
  u64 p[CHAINS];
  for (int c = 0; c < CHAINS; c++) p[c] = PG(c) + OFF(c) + CHAIN_WORD;
  for (u64 i = 0; i < n; i += CHAINS)
    for (int c = 0; c < CHAINS; c++) p[c] = RD(p[c]) + CHAIN_WORD;
  u64 s = 0;
  for (int c = 0; c < CHAINS; c++) s ^= p[c];
  return s;
}

#define STR2(x) #x
#define STR(x) STR2(x)
#define CAT2(a, b) a##b
#define CAT(a, b) CAT2(a, b)

int main(void) {
  write_csr(pmpaddr0, ~0UL >> 10);   // allow S-mode-privilege data accesses everywhere
  write_csr(pmpcfg0, 0x1f);
  write_csr(satp, (8UL << 60) | (POOL_BASE >> 12));
  asm volatile("sfence.vma");
  write_csr(mstatus, (read_csr(mstatus) & ~MSTATUS_MPP) | (1UL << 11));   // MPP = S

  set_csr(mstatus, MSTATUS_MPRV);
  u64 c0 = read_csr(mcycle), i0 = read_csr(minstret);
  u64 r = CAT(k_, BENCH)(NACC);
  u64 c1 = read_csr(mcycle), i1 = read_csr(minstret);
  clear_csr(mstatus, MSTATUS_MPRV);
  printf("RESULT bench=%s chains=%d n=%d cycles=%lu insts=%lu chk=%lx\n", STR(BENCH), CHAINS, NACC, c1 - c0,
         i1 - i0, r);
  return 0;
}
