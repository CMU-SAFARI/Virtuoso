// Revelator early speculation path.
//
// spec_engine speculates when a page-table walk *starts*. On a core with a single,
// blocking page-table walker (e.g. BOOM) TLB misses queue up behind each other, so
// that is too late: the walker itself becomes the bottleneck. This module speculates
// at TLB-miss *detection* time instead, for every missing VPN, whether or not the
// walker is free: it hashes the VPN and queues prefetches for the hashed leaf-PTE line
// and the data candidates. When the walk for that VPN eventually runs, its leaf PTE is
// (being) cached, and the data line is already on its way.
//
// Stateless with respect to walks: no invalidation and no resolution tracking. The
// speculation-degree filter decisions (tier_en / pte_en) come from spec_engine.
module spec_early #(
  parameter int PPN_W = 28,
  parameter int PA_W  = 40,
  parameter int NT    = 3,
  parameter int QD    = 16,   // pending-request queue depth
  parameter int RD    = 32    // recently-speculated VPN filter entries
) (
  input  logic              clk,
  input  logic              rst,

  input  logic              cfg_data_en,
  input  logic              cfg_pte_en,
  input  logic [1:0]        cfg_ntiers,
  input  logic [NT-1:0]     tier_en,
  input  logic              pte_en,
  input  logic [15:0]       cfg_pid,
  input  logic [PPN_W-1:0]  cfg_ppn_mask,
  input  logic [PPN_W-1:0]  cfg_ppn_base,

  input  logic              miss_valid,   // a TLB lookup missed this cycle
  input  logic [35:0]       miss_vpn,
  input  logic [11:0]       miss_off,

  input  logic              port_free,
  output logic              req_valid,
  output logic [PA_W-1:0]   req_addr
);
  localparam logic [31:0] PT_SEED = 32'h5054_5054;
  localparam int QW = $clog2(QD);
  localparam int RW = $clog2(RD);

  // @kanellok: this little module exists because of a surprise. Speculating when the *walk*
  // starts sounded right on paper, but on a core where walks queue behind each other the walk
  // start is already too late -- the miss has been sitting there for a while. So: speculate the
  // moment the TLB says "miss", whoever gets walked first. The 32-entry list below just stops
  // us from firing again for a VPN we hashed a moment ago (retries hit the TLB over and over).
  // 32 was picked by feel; it never overflowed in the runs, but I did not sweep it.
  // ---------------------------------------------------------- recent-VPN filter
  logic [RD-1:0]  rec_v;
  logic [35:0]    rec_vpn [RD];
  logic [RW-1:0]  rec_ptr;
  logic           rec_hit;
  always_comb begin
    rec_hit = 1'b0;
    for (int i = 0; i < RD; i++) if (rec_v[i] && rec_vpn[i] == miss_vpn) rec_hit = 1'b1;
  end
  wire accept = miss_valid && !rec_hit && (cfg_data_en || cfg_pte_en);

  // ---------------------------------------------------------- hash pipeline (3 stages)
  logic [63:0]   h [NT];
  logic [63:0]   hpt;
  logic [NT-1:0] hv;
  /* verilator lint_off UNUSED */
  logic          hptv;
  /* verilator lint_on UNUSED */
  for (genvar i = 0; i < NT; i++) begin : g_hash
    city_hash16 u_h (.clk, .rst, .in_valid(accept), .w0({28'b0, miss_vpn}),
                     .w1({cfg_pid, 16'b0, 32'(i + 1)}), .out_valid(hv[i]), .out(h[i]));
  end
  city_hash16 u_hpt (.clk, .rst, .in_valid(accept), .w0({37'b0, miss_vpn[35:9]}),
                     .w1({cfg_pid, 16'b0, PT_SEED}), .out_valid(hptv), .out(hpt));

  logic [8:0]  idx_q [3];   // leaf PTE index (vpn[8:0]) travelling with the hash
  logic [11:0] off_q [3];
  always_ff @(posedge clk) begin
    idx_q[0] <= miss_vpn[8:0]; off_q[0] <= miss_off;
    idx_q[1] <= idx_q[0];      off_q[1] <= off_q[0];
    idx_q[2] <= idx_q[1];      off_q[2] <= off_q[1];
  end

  // @kanellok: one address per cycle goes out, PTE line first, then tier 1, 2, 3. If the queue
  // is full we just drop the newcomer (see st_drop) -- it is speculation, nobody gets hurt.
  // Maybe nicer: drop the *oldest* instead, since a stale guess is worth less than a fresh one?
  // ---------------------------------------------------------- pending queue + serialiser
  logic [QD-1:0][NT:0][PA_W-1:0] q_addr;   // [0] = PTE line, [1..NT] = data candidates
  logic [QD-1:0][NT:0]           q_pend;
  logic [QW-1:0]   q_head, q_tail;
  logic [QW:0]     q_cnt;
  wire             q_full  = (q_cnt == (QW+1)'(QD));
  wire             q_empty = (q_cnt == '0);

  logic [NT:0] new_pend;
  always_comb begin
    new_pend[0] = cfg_pte_en && pte_en;
    for (int i = 0; i < NT; i++)
      new_pend[i+1] = cfg_data_en && (i < int'(cfg_ntiers)) && tier_en[i];
  end
  wire push = hv[0] && !q_full && (|new_pend);

  logic [$clog2(NT+1)-1:0] sel;
  always_comb begin
    sel = '0;
    for (int i = NT; i >= 0; i--) if (q_pend[q_head][i]) sel = i[$clog2(NT+1)-1:0];
  end
  assign req_valid = port_free && !q_empty;
  assign req_addr  = q_addr[q_head][sel];
  wire last = (q_pend[q_head] & ~((NT+1)'(1) << sel)) == '0;
  wire pop  = req_valid && last;

  logic [63:0] st_accept, st_issued, st_drop;
  always_ff @(posedge clk) begin
    if (rst) begin
      rec_v <= '0; rec_ptr <= '0;
      q_head <= '0; q_tail <= '0; q_cnt <= '0;
      st_accept <= '0; st_issued <= '0; st_drop <= '0;
    end else begin
      if (accept) begin
        rec_v[rec_ptr] <= 1'b1; rec_vpn[rec_ptr] <= miss_vpn; rec_ptr <= rec_ptr + 1'b1;
        st_accept <= st_accept + 1;
      end
      if (hv[0] && q_full) st_drop <= st_drop + 1;
      if (push) begin
        q_addr[q_tail][0] <= {cfg_ppn_base + (hpt[PPN_W-1:0] & cfg_ppn_mask), idx_q[2], 3'b0};
        for (int i = 0; i < NT; i++)
          q_addr[q_tail][i+1] <= {cfg_ppn_base + (h[i][PPN_W-1:0] & cfg_ppn_mask), off_q[2]};
        q_pend[q_tail] <= new_pend;
        q_tail <= q_tail + 1'b1;
      end
      if (req_valid) begin
        q_pend[q_head][sel] <= 1'b0;
        st_issued <= st_issued + 1;
        if (last) q_head <= q_head + 1'b1;
      end
      q_cnt <= q_cnt + (QW+1)'(push) - (QW+1)'(pop);
    end
  end

`ifndef SYNTHESIS
  final $display("REVELATOR_EARLY accepts=%0d issued=%0d drops=%0d", st_accept, st_issued, st_drop);
`endif
endmodule
