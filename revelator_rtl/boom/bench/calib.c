// Memory-latency calibration for the BOOM simulator (no virtual memory involved).
// Measures the cycles for cold cache misses to DRAM, with and without overlap.
#include <stdint.h>
#include <stdio.h>
#include "encoding.h"
#include "util.h"
typedef uint64_t u64;
#define RD(a) (*(volatile u64 *)(a))
#define N 64
#define STEP (4096UL * 17 + 64)

static u64 __attribute__((noinline)) dep(u64 base) {     // each miss waits for the previous one
  u64 x = 0;
  for (u64 i = 0; i < N; i++) x = RD(base + i * STEP + x);
  return x;
}
static u64 __attribute__((noinline)) indep(u64 base) {   // misses are independent (overlap allowed)
  u64 s = 0;
  for (u64 i = 0; i < N; i++) s += RD(base + i * STEP);
  return s;
}
static u64 __attribute__((noinline)) dep_again(u64 base) { return dep(base); }

int main(void) {
  u64 c0, c1, c2, c3, c4;
  c0 = read_csr(mcycle);
  dep(0x90000000UL);                 // cold: DRAM
  c1 = read_csr(mcycle);
  indep(0xA0000000UL);               // cold, independent
  c2 = read_csr(mcycle);
  dep_again(0x90000000UL);           // same lines again: L1 or L2 hits
  c3 = read_csr(mcycle);
  dep(0xB0000000UL);                 // cold again, after everything is warmed up
  c4 = read_csr(mcycle);
  printf("CALIB dep_cold=%lu indep_cold=%lu dep_warm=%lu dep_cold2=%lu (cycles per access, x100: %lu %lu %lu %lu)\n",
         c1 - c0, c2 - c1, c3 - c2, c4 - c3, (c1 - c0) * 100 / N, (c2 - c1) * 100 / N, (c3 - c2) * 100 / N,
         (c4 - c3) * 100 / N);
  return 0;
}
