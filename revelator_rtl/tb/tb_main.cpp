// Verilator testbench for the Revelator PoC MMU.
//  - OS model: physical frame map, tiered hash-based allocator (data pages + leaf PT
//    frames), 4-level radix page tables held in simulated physical memory.
//  - Memory model: behavioural L1/L2/L3 + fixed-latency DRAM (timing only).
//  - Microbenchmarks: virtual-address streams driven into the RTL one access at a time.
#include "Vrevelator_mmu.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

typedef uint64_t u64;

// ------------------------------------------------------------------ utils
struct Rng {
  u64 s;
  explicit Rng(u64 seed) : s(seed * 0x9E3779B97F4A7C15ull + 0x1234567ull) {}
  u64 next() {
    s ^= s >> 12; s ^= s << 25; s ^= s >> 27;
    return s * 0x2545F4914F6CDD1Dull;
  }
  u64 below(u64 n) { return next() % n; }
  double uni() { return (next() >> 11) * (1.0 / 9007199254740992.0); }
};

static inline u64 rotr(u64 x, int s) { return (x >> s) | (x << (64 - s)); }
// CityHash64, 16-byte key path. Must match rtl/city_hash16.sv.
static u64 city16(u64 w0, u64 w1) {
  const u64 k2 = 0x9ae16a3b2f90404full, mul = k2 + 32;
  u64 a = w0 + k2, b = w1;
  u64 c = rotr(b, 37) * mul + a;
  u64 d = (rotr(a, 25) + b) * mul;
  u64 x = (c ^ d) * mul; x ^= x >> 47;
  u64 y = (d ^ x) * mul; y ^= y >> 47;
  return y * mul;
}
static const u64 PT_SEED = 0x50545054ull;

// ------------------------------------------------------------------ OS model
struct OS {
  int ppn_bits; u64 nframes, mask; u64 pid; int tiers; bool hash_alloc;
  std::vector<uint8_t> used;
  std::unordered_map<u64, std::vector<u64>> pt;  // frame -> 512 entries
  u64 cr3;
  Rng rng;
  u64 n_data = 0, n_tier[8] = {0}, n_ptleaf = 0, n_ptleaf_hash = 0;

  OS(int bits, double util, u64 pid_, int tiers_, bool hash_, u64 seed)
      : ppn_bits(bits), nframes(1ull << bits), mask((1ull << bits) - 1), pid(pid_),
        tiers(tiers_), hash_alloc(hash_), used(1ull << bits, 0), rng(seed) {
    used[0] = 1;
    for (u64 f = 1; f < nframes; f++) used[f] = rng.uni() < util;
    cr3 = conv_alloc();
    pt[cr3].assign(512, 0);
  }
  u64 hash_frame(u64 key, u64 seed) const { return city16(key, (pid << 48) | seed) & mask; }
  u64 conv_alloc() {  // conventional allocator: any free frame (unpredictable)
    for (;;) { u64 f = rng.below(nframes); if (!used[f]) { used[f] = 1; return f; } }
  }
  u64 alloc_data(u64 vpn) {
    n_data++;
    if (hash_alloc)
      for (int i = 0; i < tiers; i++) {
        u64 f = hash_frame(vpn, i + 1);
        if (!used[f]) { used[f] = 1; n_tier[i]++; return f; }
      }
    return conv_alloc();
  }
  u64 alloc_pt(int level, u64 vpn) {
    u64 f = 0; bool ok = false;
    if (level == 1) {  // allocating a leaf PT frame
      n_ptleaf++;
      if (hash_alloc) {
        f = hash_frame(vpn >> 9, PT_SEED);
        if (!used[f]) { used[f] = 1; ok = true; n_ptleaf_hash++; }
      }
    }
    if (!ok) f = conv_alloc();
    pt[f].assign(512, 0);
    return f;
  }
  void touch(u64 vpn) {  // demand paging (fault time is not simulated)
    u64 frame = cr3;
    for (int level = 3; level >= 0; level--) {
      u64 idx = (vpn >> (9 * level)) & 0x1ff;
      u64 &e = pt[frame][idx];
      if (!(e & 1)) {
        u64 nf = level == 0 ? alloc_data(vpn) : alloc_pt(level, vpn);
        // 'e' may dangle after alloc_pt rehash -> re-lookup
        pt[frame][idx] = (nf << 12) | 1;
        frame = nf;
      } else {
        frame = e >> 12;
      }
    }
  }
  u64 read(u64 pa) const {
    auto it = pt.find(pa >> 12);
    if (it == pt.end()) return 0;
    return it->second[(pa & 0xfff) >> 3];
  }
};

// ------------------------------------------------------------------ cache model
struct Line { u64 tag = 0; bool valid = false; bool spec = false; u64 lru = 0; u64 ready = 0; };
struct Cache {
  u64 sets; int ways; std::vector<Line> l; u64 tick = 0;
  Cache(u64 bytes, int ways_) : sets(bytes / 64 / ways_), ways(ways_), l(sets * ways_) {}
  Line *find(u64 line) {
    Line *b = &l[(line % sets) * ways];
    for (int w = 0; w < ways; w++)
      if (b[w].valid && b[w].tag == line) { b[w].lru = ++tick; return &b[w]; }
    return nullptr;
  }
  void insert(u64 line, u64 ready, bool spec) {
    Line *b = &l[(line % sets) * ways], *v = &b[0];
    for (int w = 0; w < ways; w++) {
      if (!b[w].valid) { v = &b[w]; break; }
      if (b[w].lru < v->lru) v = &b[w];
    }
    v->valid = true; v->tag = line; v->spec = spec; v->ready = ready; v->lru = ++tick;
  }
};
struct Mem {
  // latencies in cycles to data available (cumulative), ~2.9 GHz core
  static constexpr u64 L1 = 4, L2 = 14, L3 = 40, DRAM = 200;
  Cache l1{64 << 10, 8}, l2{1 << 20, 16}, l3{2 << 20, 16};
  u64 dram_demand = 0, dram_spec = 0, spec_useful = 0, inval_inflight = 0, inval_installed = 0;
  // kind: 0 PTW, 1 demand, 2 spec, 3 inval. Returns completion cycle.
  u64 access(int kind, u64 pa, u64 now) {
    u64 line = pa >> 6;
    if (kind == 3) {
      Line *p = l2.find(line);
      if (p && p->spec) { (p->ready > now ? inval_inflight : inval_installed)++; p->valid = false; }
      return now;
    }
    if (kind == 2) {
      if (l1.find(line) || l2.find(line)) return now;
      u64 t;
      if (l3.find(line)) t = now + L3; else { t = now + DRAM; dram_spec++; }
      l2.insert(line, t, true);  // speculative lines live only in the private L2
      return t;
    }
    if (Line *p = l1.find(line)) return std::max(now + L1, p->ready);
    u64 t;
    if (Line *p = l2.find(line)) {
      t = std::max(now + L2, p->ready);
      if (p->spec) { spec_useful++; p->spec = false; l3.insert(line, t, false); }
    } else if (l3.find(line)) {
      t = now + L3; l2.insert(line, t, false);
    } else {
      t = now + DRAM; dram_demand++;
      l3.insert(line, t, false); l2.insert(line, t, false);
    }
    l1.insert(line, t, false);
    return t;
  }
};

// ------------------------------------------------------------------ microbenchmarks
struct Bench {
  std::string name; u64 fp_bytes; Rng rng; u64 i = 0, cur = 0, seqp = 0;
  static constexpr u64 BASE = 0x100000000000ull;
  Bench(const std::string &n, u64 fp, u64 seed) : name(n), fp_bytes(fp), rng(seed) {}
  u64 next() {
    u64 npages = fp_bytes >> 12, r;
    i++;
    if (name == "gups")   return BASE + (rng.below(fp_bytes) & ~7ull);
    if (name == "small")  return BASE + (rng.below(4ull << 20) & ~7ull);       // fits TLB reach
    if (name == "seq")    { r = BASE + cur; cur = (cur + 64) % fp_bytes; return r; }
    if (name == "stride") { r = BASE + cur; cur = (cur + 4096 + 64) % fp_bytes; return r; }
    if (name == "hotcold") {  // 80% of accesses to 1024 scattered hot pages
      u64 pg = rng.uni() < 0.8 ? (rng.below(1024) * 977) % npages : rng.below(npages);
      return BASE + (pg << 12) + (rng.below(4096) & ~7ull);
    }
    if (name == "graph") {    // sequential edge array + random vertex-property lookups
      if (i & 1) { r = BASE + (1ull << 40) + seqp; seqp = (seqp + 8) % fp_bytes; return r; }
      return BASE + (rng.below(fp_bytes) & ~7ull);
    }
    if (name == "hashprobe") {  // random bucket, then 3 more lines of the bucket
      if ((i & 3) == 1) cur = rng.below(fp_bytes - 256) & ~63ull; else cur += 64;
      return BASE + cur;
    }
    fprintf(stderr, "unknown bench %s\n", name.c_str()); exit(1);
  }
};

// ------------------------------------------------------------------ main
int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  std::string bench = "gups", label = "";
  u64 n = 200000, warm = 20000, fp_mb = 4096, seed = 1;
  double util = 0.2;
  int tiers = 3, os_tiers = -1, spec_data = 1, spec_pte = 1, filter = 1, hash_alloc = 1,
      ppn_bits = 22, thresh = 16;
  for (int a = 1; a + 1 < argc; a += 2) {
    std::string k = argv[a]; const char *v = argv[a + 1];
    if (k == "--bench") bench = v; else if (k == "--label") label = v;
    else if (k == "--n") n = atoll(v); else if (k == "--warm") warm = atoll(v);
    else if (k == "--fp-mb") fp_mb = atoll(v); else if (k == "--seed") seed = atoll(v);
    else if (k == "--util") util = atof(v); else if (k == "--tiers") tiers = atoi(v);
    else if (k == "--os-tiers") os_tiers = atoi(v);
    else if (k == "--spec-data") spec_data = atoi(v); else if (k == "--spec-pte") spec_pte = atoi(v);
    else if (k == "--filter") filter = atoi(v); else if (k == "--hash-alloc") hash_alloc = atoi(v);
    else if (k == "--ppn-bits") ppn_bits = atoi(v); else if (k == "--thresh") thresh = atoi(v);
    else { fprintf(stderr, "unknown arg %s\n", k.c_str()); return 1; }
  }
  if (os_tiers < 0) os_tiers = tiers;
  const u64 pid = 42;
  OS os(ppn_bits, util, pid, os_tiers, hash_alloc, seed);
  Mem mem;
  Bench bg(bench, fp_mb << 20, seed + 7);

  Vrevelator_mmu *d = new Vrevelator_mmu;
  d->cfg_spec_data_en = spec_data; d->cfg_spec_pte_en = spec_pte; d->cfg_filter_en = filter;
  d->cfg_ntiers = tiers; d->cfg_pid = pid; d->cfg_ppn_mask = os.mask; d->cfg_thresh = thresh;
  d->cfg_cr3 = os.cr3;
  d->req_valid = 0; d->mem_resp_valid = 0;
  d->rst = 1;
  for (int i = 0; i < 8; i++) { d->clk = 0; d->eval(); d->clk = 1; d->eval(); }
  d->rst = 0; d->clk = 0;

  u64 cycle = 0, completed = 0, accepted = 0, hash_checks = 0;
  bool resp_pend = false; u64 resp_t = 0, resp_data = 0;
  u64 va = bg.next(); os.touch(va >> 12);
  u64 c0 = 0, s0[10] = {0}, m0[5] = {0};
  bool warmed = false;
  auto snap = [&](u64 *s, u64 *m) {
    s[0] = d->st_tlb_hits; s[1] = d->st_tlb_misses; s[2] = d->st_walk_cycles; s[3] = d->st_ptw_reads;
    s[4] = d->st_walks; s[5] = d->st_data_issued; s[6] = d->st_data_covered; s[7] = d->st_pte_issued;
    s[8] = d->st_pte_correct; s[9] = d->st_inval;
    m[0] = mem.dram_demand; m[1] = mem.dram_spec; m[2] = mem.spec_useful;
    m[3] = mem.inval_inflight; m[4] = mem.inval_installed;
  };

  while (completed < warm + n) {
    d->req_valid = 1; d->req_va = va;
    d->mem_resp_valid = resp_pend && resp_t <= cycle;
    d->mem_resp_data = resp_data;
    d->eval();
    if (d->mem_resp_valid) resp_pend = false;
    if (d->mem_req_valid) {
      int kind = d->mem_req_kind; u64 pa = d->mem_req_addr;
      u64 t = mem.access(kind, pa, cycle);
      if (kind < 2) { resp_pend = true; resp_t = t; resp_data = os.read(pa); }
    }
    if (d->dbg_hv) {  // RTL hash == OS hash, on every walk
      u64 vpn = d->dbg_vpn;
      for (int i = 0; i < 3; i++) {
        u64 c = 0;
        for (int b = 0; b < 28; b++) { int k = 28 * i + b; c |= (u64)((d->dbg_cand[k / 32] >> (k % 32)) & 1) << b; }
        if (c != os.hash_frame(vpn, i + 1)) { fprintf(stderr, "HASH MISMATCH tier %d\n", i); return 2; }
      }
      if (d->dbg_ptc != os.hash_frame(vpn >> 9, PT_SEED)) { fprintf(stderr, "PT HASH MISMATCH\n"); return 2; }
      hash_checks++;
    }
    bool acc = d->req_ready, dn = d->done;
    d->clk = 1; d->eval(); d->clk = 0;
    cycle++;
    if (acc) { accepted++; va = bg.next(); os.touch(va >> 12); }
    if (dn) {
      completed++;
      if (completed == warm && !warmed) { warmed = true; c0 = cycle; d->eval(); snap(s0, m0); }
    }
    if (cycle > (warm + n) * 2000) { fprintf(stderr, "TIMEOUT\n"); return 3; }
  }
  d->eval();
  u64 s1[10], m1[5]; snap(s1, m1);
  u64 cyc = cycle - c0;
  auto S = [&](int i) { return (unsigned long long)(s1[i] - s0[i]); };
  auto M = [&](int i) { return (unsigned long long)(m1[i] - m0[i]); };
  printf("{\"label\":\"%s\",\"bench\":\"%s\",\"util\":%.2f,\"tiers\":%d,\"spec_data\":%d,\"spec_pte\":%d,"
         "\"filter\":%d,\"hash_alloc\":%d,\"fp_mb\":%llu,\"n\":%llu,\"cycles\":%llu,\"cpa\":%.2f,"
         "\"tlb_hits\":%llu,\"tlb_misses\":%llu,\"walk_cycles\":%llu,\"ptw_reads\":%llu,\"walks\":%llu,"
         "\"data_issued\":%llu,\"data_covered\":%llu,\"pte_issued\":%llu,\"pte_correct\":%llu,\"inval\":%llu,"
         "\"dram_demand\":%llu,\"dram_spec\":%llu,\"spec_useful\":%llu,\"inval_inflight\":%llu,"
         "\"inval_installed\":%llu,\"tier_en\":%d,\"pte_en\":%d,\"hash_checks\":%llu,"
         "\"os_pages\":%llu,\"os_t1\":%llu,\"os_t2\":%llu,\"os_t3\":%llu,\"os_pt\":%llu,\"os_pt_hash\":%llu}\n",
         label.c_str(), bench.c_str(), util, tiers, spec_data, spec_pte, filter, hash_alloc,
         (unsigned long long)fp_mb, (unsigned long long)n, (unsigned long long)cyc, (double)cyc / n,
         S(0), S(1), S(2), S(3), S(4), S(5), S(6), S(7), S(8), S(9), M(0), M(1), M(2), M(3), M(4),
         (int)d->dbg_tier_en, (int)d->dbg_pte_en, (unsigned long long)hash_checks,
         (unsigned long long)os.n_data, (unsigned long long)os.n_tier[0], (unsigned long long)os.n_tier[1],
         (unsigned long long)os.n_tier[2], (unsigned long long)os.n_ptleaf, (unsigned long long)os.n_ptleaf_hash);
  delete d;
  return 0;
}
