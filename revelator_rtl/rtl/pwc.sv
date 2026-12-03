// Small fully-associative page-walk cache (one per upper page-table level), FIFO replacement.
module pwc #(
  parameter int TAG_W = 27,
  parameter int PPN_W = 28,
  parameter int N     = 32
) (
  input  logic             clk,
  input  logic             rst,
  input  logic [TAG_W-1:0] lk_tag,
  output logic             lk_hit,
  output logic [PPN_W-1:0] lk_ppn,
  input  logic             wr_en,
  input  logic [TAG_W-1:0] wr_tag,
  input  logic [PPN_W-1:0] wr_ppn
);
  logic [N-1:0]           v;
  logic [TAG_W-1:0]       tag [N];
  logic [PPN_W-1:0]       ppn [N];
  logic [$clog2(N)-1:0]   ptr;

  always_comb begin
    lk_hit = 1'b0;
    lk_ppn = '0;
    for (int i = 0; i < N; i++) begin
      if (v[i] && tag[i] == lk_tag) begin
        lk_hit = 1'b1;
        lk_ppn = ppn[i];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      v   <= '0;
      ptr <= '0;
    end else if (wr_en) begin
      v[ptr]   <= 1'b1;
      tag[ptr] <= wr_tag;
      ppn[ptr] <= wr_ppn;
      ptr      <= ptr + 1'b1;
    end
  end
endmodule
