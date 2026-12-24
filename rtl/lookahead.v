// lookahead.v -- request lookahead for the HI core (MC-RISCV).
//
// An LO access granted in cycle t holds the shared memory for cycles
// t .. t+LAT-1 (the HI core can be granted again in the ack cycle t+LAT).
// If the HI core makes no shared request in that window, the LO access cannot
// delay it at all. This unit tells the arbiter when that is CERTAIN:
//
//   hi_quiet = 1  iff  interrupts are disabled (no trap can redirect the
//                      core), and the instruction at the PC and the next
//                      W-1 instructions in straight-line order are all plain
//                      computation: OP (incl. M), OP-IMM, LUI, AUIPC.
//
// Every load/store is treated as a possible shared access (its address is
// only known when it executes), and every control transfer, CSR or SYSTEM
// instruction as a change of flow. Each instruction takes at least one cycle,
// so W instructions cover at least W cycles; W = LAT is enough (tb mutation:
// W = LAT-1 lets the HI core be delayed).
//
// The window words come from the HI core's private RAM (W extra read ports:
// LUTRAM / replicated BRAM on an FPGA, or a small line buffer after fetch).

module lookahead #(
    parameter W = 4
)(
    input  [W*32-1:0] win,      // instruction words at pc, pc+4, ..., pc+4(W-1)
    input             irq_en,   // mstatus.MIE: an interrupt may be taken
    output            hi_quiet
);
    function plain(input [31:0] ins);
        case (ins[6:0])
            7'h33, 7'h13, 7'h37, 7'h17: plain = 1'b1;   // OP, OP-IMM, LUI, AUIPC
            default:                    plain = 1'b0;
        endcase
    endfunction

    reg ok;
    integer k;
    always @* begin
        ok = !irq_en;
        for (k = 0; k < W; k = k + 1)
            ok = ok & plain(win[k*32 +: 32]);
    end
    assign hi_quiet = ok;
endmodule
