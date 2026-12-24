// clint.v — core-local interruptor: the standard RISC-V machine timer and
// software interrupt, at the SiFive / QEMU-virt CLINT addresses, so standard
// software (FreeRTOS, OpenSBI-style code) can use it unchanged.
//
//   0x0200_0000  msip          rw  bit 0 -> machine software interrupt
//   0x0200_4000  mtimecmp lo   rw  timer interrupt while mtime >= mtimecmp
//   0x0200_4004  mtimecmp hi   rw
//   0x0200_BFF8  mtime lo      rw  64-bit counter, +1 every clock cycle
//   0x0200_BFFC  mtime hi      rw
//
// The timer interrupt is level-triggered: software clears it by writing a
// later mtimecmp. mtimecmp resets to all ones (no interrupt until it is set).
// To change mtimecmp safely in 32-bit halves: hi = ~0, lo = new_lo, hi = new_hi.

module clint (
    input             clk,
    input             reset,
    input             sel,          // address is in 0x0200_xxxx
    input             we,
    input      [15:0] addr,         // offset in the block
    input      [31:0] wdata,
    output reg [31:0] rdata,
    output            msip,
    output            mtip
);
    reg [63:0] mtime, mtimecmp;
    reg        msip_r;
    assign msip = msip_r;
    assign mtip = (mtime >= mtimecmp);

    wire wr = sel & we;
    always @(posedge clk) begin
        if (reset) begin
            mtime <= 64'd0; mtimecmp <= {64{1'b1}}; msip_r <= 1'b0;
        end else begin
            mtime <= mtime + 64'd1;
            if (wr) case (addr)
                16'h0000: msip_r          <= wdata[0];
                16'h4000: mtimecmp[31:0]  <= wdata;
                16'h4004: mtimecmp[63:32] <= wdata;
                16'hBFF8: mtime[31:0]     <= wdata;
                16'hBFFC: mtime[63:32]    <= wdata;
                default: ;
            endcase
        end
    end

    always @* begin
        case (addr)
            16'h0000: rdata = {31'd0, msip_r};
            16'h4000: rdata = mtimecmp[31:0];
            16'h4004: rdata = mtimecmp[63:32];
            16'hBFF8: rdata = mtime[31:0];
            16'hBFFC: rdata = mtime[63:32];
            default:  rdata = 32'd0;
        endcase
    end
endmodule
