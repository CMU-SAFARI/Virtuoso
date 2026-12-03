// Revelator proof-of-concept MMU: L2 TLB + 3 page-walk caches + 4-level radix
// page-table walker + Revelator speculation engine, sharing one memory port.
//
// Core side : one blocking data access at a time (req_va -> done).
// Memory    : mem_req_kind 0 = PTW read, 1 = demand data, 2 = speculative fetch
//             (no response), 3 = invalidate speculative line (no response).
module revelator_mmu #(
  parameter int PPN_W = 28,
  parameter int PA_W  = 40,
  parameter int NT    = 3
) (
  input  logic              clk,
  input  logic              rst,

  input  logic              cfg_spec_data_en,
  input  logic              cfg_spec_pte_en,
  input  logic              cfg_filter_en,
  input  logic [1:0]        cfg_ntiers,
  input  logic [15:0]       cfg_pid,
  input  logic [PPN_W-1:0]  cfg_ppn_mask,
  input  logic [8:0]        cfg_thresh,
  input  logic [PPN_W-1:0]  cfg_cr3,

  input  logic              req_valid,
  input  logic [47:0]       req_va,
  output logic              req_ready,
  output logic              done,

  output logic              mem_req_valid,
  output logic [1:0]        mem_req_kind,
  output logic [PA_W-1:0]   mem_req_addr,
  input  logic              mem_resp_valid,
  input  logic [63:0]       mem_resp_data,

  output logic [63:0]       st_tlb_hits,
  output logic [63:0]       st_tlb_misses,
  output logic [63:0]       st_walk_cycles,
  output logic [63:0]       st_ptw_reads,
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
  typedef enum logic [2:0] {S_IDLE, S_LOOKUP, S_WALK_REQ, S_WALK_WAIT, S_DATA_REQ, S_DATA_WAIT} state_e;
  state_e state;

  logic [47:0]      va_q;
  logic [1:0]       level;     // 3 = PML4 ... 0 = PT (leaf)
  logic [PPN_W-1:0] base, ppn_q;

  wire [35:0] vpn = va_q[47:12];
  wire [PPN_W-1:0] resp_ppn = mem_resp_data[12 +: PPN_W];

  // ---------------------------------------------------------------- TLB
  logic tlb_hit, tlb_wr;
  logic [PPN_W-1:0] tlb_ppn;
  tlb #(.VPN_W(36), .PPN_W(PPN_W), .SETS(512), .WAYS(4)) u_tlb (
    .clk, .rst, .lk_vpn(vpn), .lk_hit(tlb_hit), .lk_ppn(tlb_ppn),
    .wr_en(tlb_wr), .wr_vpn(vpn), .wr_ppn(resp_ppn)
  );

  // ---------------------------------------------------------------- PWCs
  logic pd_hit, pdpt_hit, pml4_hit;
  logic [PPN_W-1:0] pd_ppn, pdpt_ppn, pml4_ppn;
  wire walk_resp = (state == S_WALK_WAIT) && mem_resp_valid;
  pwc #(.TAG_W(27), .PPN_W(PPN_W), .N(32)) u_pwc_pd (
    .clk, .rst, .lk_tag(va_q[47:21]), .lk_hit(pd_hit), .lk_ppn(pd_ppn),
    .wr_en(walk_resp && level == 2'd1), .wr_tag(va_q[47:21]), .wr_ppn(resp_ppn));
  pwc #(.TAG_W(18), .PPN_W(PPN_W), .N(8)) u_pwc_pdpt (
    .clk, .rst, .lk_tag(va_q[47:30]), .lk_hit(pdpt_hit), .lk_ppn(pdpt_ppn),
    .wr_en(walk_resp && level == 2'd2), .wr_tag(va_q[47:30]), .wr_ppn(resp_ppn));
  pwc #(.TAG_W(9), .PPN_W(PPN_W), .N(4)) u_pwc_pml4 (
    .clk, .rst, .lk_tag(va_q[47:39]), .lk_hit(pml4_hit), .lk_ppn(pml4_ppn),
    .wr_en(walk_resp && level == 2'd3), .wr_tag(va_q[47:39]), .wr_ppn(resp_ppn));

  // ---------------------------------------------------------------- spec engine
  wire spec_start = (state == S_LOOKUP) && !tlb_hit;
  wire resolve    = walk_resp && level == 2'd0;
  assign tlb_wr   = resolve;
  wire port_free  = !(state == S_WALK_REQ || state == S_DATA_REQ);

  logic            sp_valid, sp_inval, sp_busy;
  logic [PA_W-1:0] sp_addr;
  spec_engine #(.PPN_W(PPN_W), .PA_W(PA_W), .NT(NT)) u_spec (
    .clk, .rst,
    .cfg_data_en(cfg_spec_data_en), .cfg_pte_en(cfg_spec_pte_en),
    .cfg_filter_en, .cfg_pte_nofilter(1'b0), .cfg_ntiers, .cfg_pid, .cfg_ppn_mask, .cfg_ppn_base('0), .cfg_thresh,
    .mon_start(spec_start), .start(spec_start), .vpn(vpn), .off(va_q[11:0]),
    .leaf_issued((state == S_WALK_REQ || state == S_WALK_WAIT) && level == 2'd0),
    .pt_base_valid(state == S_WALK_REQ && level == 2'd0), .pt_base(base),
    .resolve(resolve), .true_ppn(resp_ppn),
    .port_free(port_free),
    .req_valid(sp_valid), .req_inval(sp_inval), .req_addr(sp_addr), .busy(sp_busy),
    .st_walks, .st_data_issued, .st_data_covered, .st_pte_issued, .st_pte_correct, .st_inval,
    .dbg_tier_en, .dbg_pte_en, .dbg_hv, .dbg_vpn, .dbg_cand, .dbg_ptc
  );

  // ---------------------------------------------------------------- memory port
  logic [8:0] idx;
  always_comb begin
    unique case (level)
      2'd3:    idx = va_q[47:39];
      2'd2:    idx = va_q[38:30];
      2'd1:    idx = va_q[29:21];
      default: idx = va_q[20:12];
    endcase
    mem_req_valid = 1'b0; mem_req_kind = 2'd0; mem_req_addr = '0;
    if (state == S_WALK_REQ) begin
      mem_req_valid = 1'b1; mem_req_kind = 2'd0; mem_req_addr = {base, idx, 3'b0};
    end else if (state == S_DATA_REQ) begin
      mem_req_valid = 1'b1; mem_req_kind = 2'd1; mem_req_addr = {ppn_q, va_q[11:0]};
    end else if (sp_valid) begin
      mem_req_valid = 1'b1; mem_req_kind = sp_inval ? 2'd3 : 2'd2; mem_req_addr = sp_addr;
    end
  end

  assign req_ready = (state == S_IDLE) && !sp_busy;
  assign done      = (state == S_DATA_WAIT) && mem_resp_valid;

  // ---------------------------------------------------------------- FSM
  always_ff @(posedge clk) begin
    if (rst) begin
      state <= S_IDLE;
      st_tlb_hits <= '0; st_tlb_misses <= '0; st_walk_cycles <= '0; st_ptw_reads <= '0;
    end else begin
      if (state == S_WALK_REQ || state == S_WALK_WAIT) st_walk_cycles <= st_walk_cycles + 1;
      unique case (state)
        S_IDLE: if (req_valid && !sp_busy) begin
          va_q  <= req_va;
          state <= S_LOOKUP;
        end
        S_LOOKUP: begin
          if (tlb_hit) begin
            ppn_q <= tlb_ppn;
            state <= S_DATA_REQ;
            st_tlb_hits <= st_tlb_hits + 1;
          end else begin
            st_tlb_misses <= st_tlb_misses + 1;
            if (pd_hit)        begin level <= 2'd0; base <= pd_ppn;   end
            else if (pdpt_hit) begin level <= 2'd1; base <= pdpt_ppn; end
            else if (pml4_hit) begin level <= 2'd2; base <= pml4_ppn; end
            else               begin level <= 2'd3; base <= cfg_cr3;  end
            state <= S_WALK_REQ;
          end
        end
        S_WALK_REQ: begin
          st_ptw_reads <= st_ptw_reads + 1;
          state <= S_WALK_WAIT;
        end
        S_WALK_WAIT: if (mem_resp_valid) begin
          if (level == 2'd0) begin
            ppn_q <= resp_ppn;
            state <= S_DATA_REQ;
          end else begin
            base  <= resp_ppn;
            level <= level - 2'd1;
            state <= S_WALK_REQ;
          end
        end
        S_DATA_REQ:  state <= S_DATA_WAIT;
        S_DATA_WAIT: if (mem_resp_valid) state <= S_IDLE;
        default:     state <= S_IDLE;
      endcase
    end
  end
endmodule
