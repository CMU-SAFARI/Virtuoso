// Revelator speculation engine.
//
// On an L2 TLB miss (start), recomputes the OS allocator's hashes:
//   data tier i : PPN_i  = CityHash(VPN, PID, seed_i)      & ppn_mask   (i = 0..NT-1)
//   leaf PT     : PT_PPN = CityHash(VPN >> 9, PID, PT_SEED) & ppn_mask
// and issues speculative fetches (PTE cache line, then data candidates in tier order)
// on the memory port whenever the page-table walker is not using it.
//
// When the walk resolves, every issued address that turned out wrong is invalidated
// (address log -> INVAL requests), and per-tier tmatch counters feed the
// speculation-degree filter (memory-utilisation monitor): a tier whose share of
// resolved walks in the last 256-walk epoch is below cfg_thresh is not speculated on.
module spec_engine #(
  parameter int PPN_W = 28,
  parameter int PA_W  = 40,
  parameter int NT    = 3
) (
  input  logic              clk,
  input  logic              rst,

  input  logic              cfg_data_en,
  input  logic              cfg_pte_en,
  input  logic              cfg_filter_en,
  input  logic              cfg_pte_nofilter,  // true leaf-PT frame not observable: never filter PTE speculation
  input  logic [1:0]        cfg_ntiers,
  input  logic [15:0]       cfg_pid,
  input  logic [PPN_W-1:0]  cfg_ppn_mask,
  input  logic [PPN_W-1:0]  cfg_ppn_base,   // first frame of the hash-allocated pool
  input  logic [8:0]        cfg_thresh,

  input  logic              mon_start,    // pulse: any walk begins (statistics only)
  input  logic              start,        // pulse: TLB miss, walk begins
  input  logic [35:0]       vpn,
  input  logic [11:0]       off,
  input  logic              leaf_issued,  // walker has already requested the leaf PTE
  input  logic              pt_base_valid,
  input  logic [PPN_W-1:0]  pt_base,      // true leaf page-table frame
  input  logic              resolve,      // pulse: walk done
  input  logic [PPN_W-1:0]  true_ppn,

  input  logic              port_free,
  output logic              req_valid,
  output logic              req_inval,    // 0: speculative fetch, 1: invalidate
  output logic [PA_W-1:0]   req_addr,
  output logic              busy,

  output logic [63:0]       st_walks,
  output logic [63:0]       st_data_issued,
  output logic [63:0]       st_data_covered,
  output logic [63:0]       st_pte_issued,
  output logic [63:0]       st_pte_correct,
  output logic [63:0]       st_inval,
  output logic [NT-1:0]     dbg_tier_en,
  output logic              dbg_pte_en,
  output logic              dbg_hv,
  output logic [35:0]       dbg_vpn,
  output logic [NT*PPN_W-1:0] dbg_cand,
  output logic [PPN_W-1:0]  dbg_ptc
);
  localparam logic [31:0] PT_SEED = 32'h5054_5054;

  // ------------------------------------------------------------ hash units
  logic [63:0] h   [NT];
  logic [63:0] hpt;
  logic [NT-1:0] hvalid;
  /* verilator lint_off UNUSED */
  logic        hpt_valid;
  /* verilator lint_on UNUSED */

  for (genvar i = 0; i < NT; i++) begin : g_hash
    city_hash16 u_h (
      .clk, .rst, .in_valid(start),
      .w0({28'b0, vpn}),
      .w1({cfg_pid, 16'b0, 32'(i + 1)}),
      .out_valid(hvalid[i]), .out(h[i])
    );
  end
  city_hash16 u_hpt (
    .clk, .rst, .in_valid(start),
    .w0({37'b0, vpn[35:9]}),
    .w1({cfg_pid, 16'b0, PT_SEED}),
    .out_valid(hpt_valid), .out(hpt)
  );

  // ------------------------------------------------------------ state
  logic              active, hv, res_pend;
  logic [35:0]       vpn_q;
  logic [11:0]       off_q;
  logic [PPN_W-1:0]  cand [NT];
  logic [PPN_W-1:0]  ptc;
  logic [NT-1:0]     pend, issued, inv;
  logic              pend_pte, issued_pte, inv_pte;
  logic [PPN_W-1:0]  true_q, ptb_q;
  logic              ptb_v;

  // @kanellok: the filter below is deliberately dumb: per tier, "were you the right answer
  // often enough in the last 256 walks?". It fixed the 3-tier slowdowns on BOOM, but it only
  // looks at accuracy. The cases that still lose (lots of walkers, 50% full pool) lose because
  // the core is already overlapping everything, so even a 39%-accurate tier 1 is mostly noise.
  // Idea to try: make the threshold depend on how busy the miss slots / bus are -- speculate
  // freely when the memory system is idle, get picky when it is saturated.
  // degree filter
  logic [NT-1:0]     en_tier;
  logic              en_pte;
  logic [8:0]        cnt_tier [NT];
  logic [8:0]        cnt_pte;
  logic [7:0]        epoch;

  wire [NT-1:0] eff_tier = cfg_filter_en ? en_tier : '1;
  wire          eff_pte  = (cfg_filter_en && !cfg_pte_nofilter) ? en_pte : 1'b1;

  // new candidates (cycle the hashes come out)
  logic [PPN_W-1:0] ncand [NT];
  logic [NT-1:0]    npend;
  always_comb begin
    for (int i = 0; i < NT; i++) ncand[i] = cfg_ppn_base + (h[i][PPN_W-1:0] & cfg_ppn_mask);
    for (int i = 0; i < NT; i++) begin
      npend[i] = cfg_data_en && (i < int'(cfg_ntiers)) && eff_tier[i];
      for (int j = 0; j < i; j++)
        if (ncand[j] == ncand[i]) npend[i] = 1'b0;   // duplicate candidate
    end
  end

  // tmatch logic at resolution
  logic [NT-1:0] tmatch, fmatch;
  logic          pt_match;
  always_comb begin
    for (int i = 0; i < NT; i++) tmatch[i] = (cand[i] == true_q);
    fmatch = tmatch & (~tmatch + 1'b1);
    pt_match    = ptb_v && (ptc == ptb_q);
  end

  // ------------------------------------------------------------ port requests
  wire can_issue = port_free && hv && active && !res_pend && !resolve;
  wire do_resolve = res_pend && hv;

  logic [$clog2(NT+1)-1:0] sel;
  logic                    sel_v;
  always_comb begin
    sel = '0; sel_v = 1'b0;
    for (int i = NT - 1; i >= 0; i--) if (pend[i]) begin sel = i[$clog2(NT+1)-1:0]; sel_v = 1'b1; end
  end
  logic [$clog2(NT+1)-1:0] isel;
  logic                    isel_v;
  always_comb begin
    isel = '0; isel_v = 1'b0;
    for (int i = NT - 1; i >= 0; i--) if (inv[i]) begin isel = i[$clog2(NT+1)-1:0]; isel_v = 1'b1; end
  end

  wire issue_pte  = can_issue && pend_pte && !leaf_issued;
  wire issue_data = can_issue && !issue_pte && sel_v;
  // @kanellok: these invalidations work nicely in the standalone model (about half of the wrong
  // fetches get cancelled before the line arrives). In BOOM they are simply dropped, because
  // there is no clean way to cancel an in-flight miss. If we ever want the full win on a real
  // core, this is probably the first thing to build properly.
  wire inval_pte  = port_free && !active && inv_pte;
  wire inval_data = port_free && !active && !inv_pte && isel_v;

  always_comb begin
    req_valid = issue_pte | issue_data | inval_pte | inval_data;
    req_inval = inval_pte | inval_data;
    req_addr  = '0;
    if (issue_pte || inval_pte) req_addr = {ptc, vpn_q[8:0], 3'b0};
    else if (issue_data)        req_addr = {cand[sel[$clog2(NT)-1:0]], off_q};
    else if (inval_data)        req_addr = {cand[isel[$clog2(NT)-1:0]], off_q};
  end

  assign busy = active | (|inv) | inv_pte;

  // ------------------------------------------------------------ sequential
  always_ff @(posedge clk) begin
    if (rst) begin
      active <= 1'b0; hv <= 1'b0; res_pend <= 1'b0; ptb_v <= 1'b0;
      pend <= '0; issued <= '0; inv <= '0;
      pend_pte <= 1'b0; issued_pte <= 1'b0; inv_pte <= 1'b0;
      en_tier <= '1; en_pte <= 1'b1; cnt_pte <= '0; epoch <= '0;
      for (int i = 0; i < NT; i++) cnt_tier[i] <= '0;
      st_walks <= '0; st_data_issued <= '0; st_data_covered <= '0;
      st_pte_issued <= '0; st_pte_correct <= '0; st_inval <= '0;
    end else begin
      if (start) begin
        active <= 1'b1; hv <= 1'b0; res_pend <= 1'b0; ptb_v <= 1'b0;
        vpn_q <= vpn; off_q <= off;
        pend <= '0; issued <= '0; pend_pte <= 1'b0; issued_pte <= 1'b0;
      end

      if (hvalid[0]) begin
        hv <= 1'b1;
        for (int i = 0; i < NT; i++) cand[i] <= ncand[i];
        ptc <= cfg_ppn_base + (hpt[PPN_W-1:0] & cfg_ppn_mask);
        if (!(res_pend || resolve)) begin
          pend     <= npend;
          pend_pte <= cfg_pte_en && eff_pte && !leaf_issued;
        end
      end

      if (pt_base_valid) begin ptb_v <= 1'b1; ptb_q <= pt_base; end
      if (leaf_issued) pend_pte <= 1'b0;

      if (issue_pte) begin
        pend_pte <= 1'b0; issued_pte <= 1'b1; st_pte_issued <= st_pte_issued + 1;
      end
      if (issue_data) begin
        pend[sel[$clog2(NT)-1:0]]   <= 1'b0;
        issued[sel[$clog2(NT)-1:0]] <= 1'b1;
        st_data_issued <= st_data_issued + 1;
      end

      if (resolve && active) begin
        res_pend <= 1'b1; true_q <= true_ppn;
        pend <= '0; pend_pte <= 1'b0;
      end

      if (do_resolve) begin
        res_pend <= 1'b0; active <= 1'b0;
        inv      <= issued & ~tmatch;
        inv_pte  <= issued_pte & ~pt_match;
        issued   <= '0; issued_pte <= 1'b0;
        st_walks <= st_walks + 1;
        if (|(issued & tmatch))      st_data_covered <= st_data_covered + 1;
        if (issued_pte && pt_match) st_pte_correct  <= st_pte_correct + 1;

        // degree filter: per-tier share of resolved walks, 256-walk epochs
        epoch <= epoch + 1'b1;
        if (epoch == 8'hff) begin
          for (int i = 0; i < NT; i++) begin
            en_tier[i]  <= (cnt_tier[i] + 9'(fmatch[i])) >= cfg_thresh;
            cnt_tier[i] <= '0;
          end
          en_pte  <= (cnt_pte + 9'(pt_match)) >= cfg_thresh;
          cnt_pte <= '0;
        end else begin
          for (int i = 0; i < NT; i++) cnt_tier[i] <= cnt_tier[i] + 9'(fmatch[i]);
          cnt_pte <= cnt_pte + 9'(pt_match);
        end
      end

      if (inval_pte) begin inv_pte <= 1'b0; st_inval <= st_inval + 1; end
      if (inval_data) begin
        inv[isel[$clog2(NT)-1:0]] <= 1'b0; st_inval <= st_inval + 1;
      end
    end
  end

  // walk-time monitor, independent of whether speculation is enabled
  logic        mon_active;
  logic [63:0] mon_walks, mon_walk_cycles;
  always_ff @(posedge clk) begin
    if (rst) begin mon_active <= 1'b0; mon_walks <= '0; mon_walk_cycles <= '0; end
    else begin
      if (mon_start) begin mon_active <= 1'b1; mon_walks <= mon_walks + 1; end
      else if (resolve) mon_active <= 1'b0;
      if (mon_active) mon_walk_cycles <= mon_walk_cycles + 1;
    end
  end

`ifndef SYNTHESIS
  final $display("REVELATOR_STATS walks=%0d data_issued=%0d data_covered=%0d pte_issued=%0d inval=%0d tier_en=%b mon_walks=%0d mon_walk_cycles=%0d",
                 st_walks, st_data_issued, st_data_covered, st_pte_issued, st_inval, eff_tier, mon_walks, mon_walk_cycles);
`endif

  assign dbg_tier_en = eff_tier;
  assign dbg_pte_en  = eff_pte;
  assign dbg_hv      = hv & active;
  assign dbg_vpn     = vpn_q;
  assign dbg_ptc     = ptc;
  for (genvar i = 0; i < NT; i++) begin : g_dbg
    assign dbg_cand[i*PPN_W +: PPN_W] = cand[i];
  end
endmodule
