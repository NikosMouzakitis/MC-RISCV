// fpga_shared_mem.v -- shared_mem.v for the FPGA build: the same fixed
// latency (ack LAT cycles after req, rdata read at req), with the memory
// array in its own block so that synthesis infers block RAM, and a loader
// port that clears or fills the memory while the SoC is held in reset (the
// simulation starts every run from an all-zero memory).
module fpga_shared_mem #(
    parameter WORDS = 32768,
    parameter LAT   = 4
)(
    input             clk,
    input             reset,
    input             req,
    input      [31:0] addr,
    input             we,
    input      [31:0] wdata,
    input      [3:0]  be,
    output            ack,
    output reg [31:0] rdata,
    input             ld_we,
    input      [31:0] ld_widx,
    input      [31:0] ld_wdata
);
    localparam AW = $clog2(WORDS);
    reg [7:0] m0 [0:WORDS-1];
    reg [7:0] m1 [0:WORDS-1];
    reg [7:0] m2 [0:WORDS-1];
    reg [7:0] m3 [0:WORDS-1];

    reg busy;
    reg [15:0] cnt;
    assign ack = busy && (cnt == 0);

    wire          go = ~reset & req;
    wire [AW-1:0] a  = reset ? ld_widx[AW-1:0] : addr[AW+1:2];
    wire          w  = reset ? ld_we : go & we;
    wire [31:0]   wd = reset ? ld_wdata : wdata;
    wire [3:0]    wb = reset ? 4'hF : be;

    always @(posedge clk) begin
        if (w & wb[0]) m0[a] <= wd[7:0];
        if (w & wb[1]) m1[a] <= wd[15:8];
        if (w & wb[2]) m2[a] <= wd[23:16];
        if (w & wb[3]) m3[a] <= wd[31:24];
        if (go) rdata <= {m3[a], m2[a], m1[a], m0[a]};
    end

    always @(posedge clk) begin
        if (reset) begin
            busy <= 1'b0; cnt <= 0;
        end else if (req) begin
            busy <= 1'b1; cnt <= LAT - 1;
        end else if (busy) begin
            if (cnt == 0) busy <= 1'b0;
            else          cnt  <= cnt - 1'b1;
        end
    end
endmodule
