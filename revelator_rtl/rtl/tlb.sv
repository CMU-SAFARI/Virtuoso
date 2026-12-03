// Set-associative TLB (models the L2 TLB), round-robin replacement per set.
module tlb #(
  parameter int VPN_W = 36,
  parameter int PPN_W = 28,
  parameter int SETS  = 512,
  parameter int WAYS  = 4
) (
  input  logic             clk,
  input  logic             rst,
  input  logic [VPN_W-1:0] lk_vpn,
  output logic             lk_hit,
  output logic [PPN_W-1:0] lk_ppn,
  input  logic             wr_en,
  input  logic [VPN_W-1:0] wr_vpn,
  input  logic [PPN_W-1:0] wr_ppn
);
  localparam int IDX_W = $clog2(SETS);
  localparam int TAG_W = VPN_W - IDX_W;
  localparam int WAY_W = $clog2(WAYS);

  logic [SETS*WAYS-1:0] v;
  logic [TAG_W-1:0] tag [SETS*WAYS];
  logic [PPN_W-1:0] ppn [SETS*WAYS];
  logic [SETS-1:0][WAY_W-1:0] rr;

  wire [IDX_W-1:0] lk_set = lk_vpn[IDX_W-1:0];
  wire [IDX_W-1:0] wr_set = wr_vpn[IDX_W-1:0];

  always_comb begin
    lk_hit = 1'b0;
    lk_ppn = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (v[{lk_set, w[WAY_W-1:0]}] && tag[{lk_set, w[WAY_W-1:0]}] == lk_vpn[VPN_W-1:IDX_W]) begin
        lk_hit = 1'b1;
        lk_ppn = ppn[{lk_set, w[WAY_W-1:0]}];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      v  <= '0;
      rr <= '0;
    end else if (wr_en) begin
      v  [{wr_set, rr[wr_set]}] <= 1'b1;
      tag[{wr_set, rr[wr_set]}] <= wr_vpn[VPN_W-1:IDX_W];
      ppn[{wr_set, rr[wr_set]}] <= wr_ppn;
      rr[wr_set] <= rr[wr_set] + 1'b1;
    end
  end
endmodule
