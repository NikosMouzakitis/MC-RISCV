// lookahead_st.v -- request lookahead from a link-time side table (MC-RISCV).
//
// Same contract as lookahead.v / lookahead2.v: hi_quiet = 1 only when it is
// CERTAIN that the HI core makes no shared-bus request in the next W
// instructions. The control-flow part of lookahead2 (all paths, calls and
// returns, constants) is precomputed per instruction by scripts/side_table.py;
// the hardware keeps only the dynamic check:
//   entry[32]   q    : the window from this pc can be quiet at all
//   entry[31:0] mask : registers that must hold a safe local pointer now
//   safe_in          : one bit per register, kept from the core's write port
// The cost does not grow with W (lookahead2 reads 2^W - 1 words).
//
// Interrupts (IRQ = 1): with mstatus.MIE = 1 an interrupt may be taken before
// any instruction of the window, and the handler runs instead. The window is
// still quiet when
//   entry[33] qi : (tool) the handler's registers keep their value of now at
//                  every point of the window, and
//   hentry       : the table entry of the handler (mtvec, direct mode) is
//                  quiet with its mask satisfied now.
// With IRQ = 0, or mtvec in vectored mode, MIE = 1 means "not quiet".
module lookahead_st #(
    parameter IRQ = 0
)(
    input  [33:0] entry,     // side-table word for the current pc
    input  [33:0] hentry,    // side-table word for the interrupt handler entry
    input  [31:0] safe_in,
    input         irq_en,    // mstatus.MIE
    input         irq_direct,// mtvec MODE 0: every interrupt enters at the handler
    output        hi_quiet
);
    wire win_ok = entry[32] & ~|(entry[31:0] & ~safe_in);
    wire hnd_ok = (IRQ != 0) & irq_direct & entry[33] & hentry[32] & ~|(hentry[31:0] & ~safe_in);
    assign hi_quiet = win_ok & (~irq_en | hnd_ok);
endmodule
