// CityHash64 specialised to a fixed 16-byte key {w1, w0} (the 8..16 byte path),
// pipelined into 3 stages. The OS model in tb/ computes the identical function.
module city_hash16 (
  input  logic        clk,
  input  logic        rst,
  input  logic        in_valid,
  input  logic [63:0] w0,
  input  logic [63:0] w1,
  output logic        out_valid,
  output logic [63:0] out
);
  // @kanellok: three pipeline stages because of the three 64-bit multiplies in a row -- that
  // is what I guessed would be needed for timing, I have not synthesised it. Fun question for
  // later: do we even need CityHash-quality mixing here? The allocator only needs "spread VPNs
  // over frames, differently per seed". A xor-fold or a single multiply might do, and would
  // make the hash a 1-cycle affair. Worth a quick collision experiment in mkimg.py first!
  localparam logic [63:0] K2  = 64'h9ae16a3b2f90404f;
  localparam logic [63:0] MUL = K2 + 64'd32;  // k2 + len*2, len = 16

  function automatic logic [63:0] rotr(input logic [63:0] x, input int unsigned s);
    return (x >> s) | (x << (64 - s));
  endfunction

  // stage 1
  logic [63:0] a0, c0, d0, c1, d1;
  logic        v1;
  always_comb begin
    a0 = w0 + K2;
    c0 = rotr(w1, 37) * MUL + a0;
    d0 = (rotr(a0, 25) + w1) * MUL;
  end

  // stage 2
  logic [63:0] x0, x2, d2;
  logic        v2;
  always_comb begin
    x0 = (c1 ^ d1) * MUL;
    x0 = x0 ^ (x0 >> 47);
  end

  // stage 3
  logic [63:0] y0;
  always_comb begin
    y0 = (d2 ^ x2) * MUL;
    y0 = y0 ^ (y0 >> 47);
    y0 = y0 * MUL;
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      v1 <= 1'b0; v2 <= 1'b0; out_valid <= 1'b0;
    end else begin
      v1 <= in_valid; v2 <= v1; out_valid <= v2;
    end
    c1 <= c0; d1 <= d0;
    x2 <= x0; d2 <= d1;
    out <= y0;
  end
endmodule
