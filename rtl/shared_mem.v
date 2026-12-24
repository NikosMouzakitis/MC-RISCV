// shared_mem.v — the shared memory behind the arbiter, with a fixed latency.
//
// Models a slow shared memory (an off-chip DRAM / L2 stand-in). Every access,
// read or write, occupies the memory for exactly LAT cycles:
//   cycle t        : req (from the arbiter's grant)
//   cycle t + LAT  : ack (rdata valid for reads)
// A new req may arrive in the ack cycle, so back-to-back transfers keep the
// memory 100% busy. The fixed latency keeps the experiment clean: every extra
// cycle the HI core sees comes from arbitration, not from the memory itself.

module shared_mem #(
    parameter WORDS = 4096,       // 16 KB
    parameter LAT   = 4           // cycles per access (>= 1)
)(
    input             clk,
    input             reset,
    input             req,
    input      [31:0] addr,       // byte address (only the low bits are used)
    input             we,
    input      [31:0] wdata,
    input      [3:0]  be,
    output            ack,
    output reg [31:0] rdata
);
    reg [31:0] mem [0:WORDS-1];
    wire [31:0] widx = (addr >> 2) & (WORDS - 1);

    reg busy;
    reg [15:0] cnt;
    assign ack = busy && (cnt == 0);

    always @(posedge clk) begin
        if (reset) begin
            busy <= 1'b0; cnt <= 0;
        end else if (req) begin
            busy <= 1'b1; cnt <= LAT - 1;
            rdata <= mem[widx];
            if (we) begin
                if (be[0]) mem[widx][7:0]   <= wdata[7:0];
                if (be[1]) mem[widx][15:8]  <= wdata[15:8];
                if (be[2]) mem[widx][23:16] <= wdata[23:16];
                if (be[3]) mem[widx][31:24] <= wdata[31:24];
            end
        end else if (busy) begin
            if (cnt == 0) busy <= 1'b0;
            else          cnt  <= cnt - 1'b1;
        end
    end
endmodule
