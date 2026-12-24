// budget_monitor.v — hardware execution-budget monitor for the HI task.
//
// Mixed-criticality model (Vestal / AMC): a HI task has two WCET estimates,
//   C_LO : optimistic budget, valid while LO tasks run alongside it
//   C_HI : pessimistic, certified budget
// The system runs in LO mode. If a HI job is still running after C_LO cycles
// it has OVERRUN, and the system must enter HI mode: LO work is dropped so
// that the HI job can still meet its deadline.
//
// This block detects the overrun in hardware and, if enabled, switches the
// arbiter to HI mode in the same cycle. No interrupt, no software on the
// critical path:
//
//   cycle t     : elapsed == budget  ->  overrun = 1, mode_set = 1
//   cycle t + 1 : arbiter.mode = 1   ->  no new LO grant from here on
//   at most L-1 cycles later the LO transfer already in flight (if any) ends.
//
// Registers (HI core, 0x1200_0000):
//   0x00 START    w   any value: a job starts, elapsed := 0, running := 1
//   0x04 STOP     w   any value: the job ends, running := 0
//                     (with AUTO_RETURN and a switch made by this monitor:
//                      back to LO mode, i.e. mode_clr)
//   0x08 BUDGET   rw  C_LO in cycles
//   0x0C CFG      rw  bit0 HW_SWITCH  : overrun -> HI mode in hardware
//                     bit1 AUTO_RETURN: STOP -> back to LO mode
//   0x10 ELAPSED  r   cycles since START
//   0x14 OVERRUNS r   number of jobs that overran
//   0x18 STATUS   r   bit0 running, bit1 overran (this job), bit2 switched
//   0x1C CREDIT   rw  interference credit X, cycles (CFG bit2)
//   0x20 PACE     rw  pacing: +1 cycle of allowance every PACE cycles (0 = off)
//   0x24 STALLS   r   cycles the HI core waited for the bus in this job
//   0x28 OUTSIDE  rw  bit0: lookahead (CFG bit3) is enforced outside the jobs too: between STOP
//                     and START an LO access needs hi_quiet as well, so none that can delay the
//                     job is in flight when it starts (no release blocking). 0 after reset.
//   CFG bit3 LOOKAHEAD: lo_free = hi_quiet (see lookahead.v). An LO access
//   granted while the HI core is certain not to request the bus in the next
//   LAT cycles cannot delay it, so the arbiter grants it even in HI mode or
//   with the credit used up. It causes no HI stall, so it uses no credit.
//
// Interference credit (CFG bit2 CREDIT): instead of a time budget C_LO, the
// monitor counts the cycles the HI core actually waits for the bus (hi_wait)
// during the job. Because the HI core is the only master of its private memory
// and has one access in flight, its job time is exactly
//     elapsed = C_alone + stalls
// so keeping stalls <= X bounds the job by C_alone + X without any profile or
// progress model. LO masters are allowed only while one more LO access cannot
// push stalls past X:  lo_block = running && stalls + MARGIN > X,
// MARGIN = the most stall one LO access can still add (LAT + 1).
// With PACE != 0 the credit is also released gradually (graded throttling):
// LO is allowed only while stalls <= allowance, and the allowance grows by 1
// every PACE cycles, so LO work is spread over the job instead of spending
// the whole credit at the start and then starving.
//
// With HW_SWITCH = 0 the monitor still detects overruns (overrun output),
// so the testbench can time a software monitor against the same instant.
//
// Elapsed time is wall-clock cycles. That is correct here because the HI core
// runs only the HI task; with a preemptive RTOS the kernel would pause the
// count on a context switch (a PAUSE register, future work).

module budget_monitor #(
    parameter MARGIN = 5            // max HI stall one LO access can still add
)(
    input             clk,
    input             reset,
    // CPU side
    input             sel,
    input             we,
    input      [7:0]  addr,
    input      [31:0] wdata,
    output reg [31:0] rdata,
    // reset values
    input      [31:0] init_budget,
    input      [3:0]  init_cfg,
    input      [31:0] init_credit,
    input      [31:0] init_pace,
    input             hi_wait,      // HI core requests the shared bus and is not granted
    output            lo_block,     // credit: no new LO grant
    input             hi_quiet,     // lookahead: HI core will not request in the next LAT cycles
    output            lo_free,      // LO grants are harmless now
    output            la_mode,      // CFG bit3
    // to the arbiter / observation
    output            overrun,      // 1-cycle pulse at the budget-exhaustion cycle
    output            mode_set,
    output            mode_clr,
`ifdef FPGA
    input             init_outside, // reset value of OUTSIDE (the host sets it before a run)
    output     [31:0] obs_stalls,   // FPGA measurement unit (the testbench reads them directly)
    output     [31:0] obs_elapsed,
`endif
    output reg        running
);
    reg [31:0] budget, elapsed, overruns;
    reg [3:0]  cfg;
    reg [31:0] credit, pace, stalls, allow, pcnt;
`ifdef FPGA
    assign obs_stalls = stalls; assign obs_elapsed = elapsed;
`endif
    reg        overran, switched;
    reg        outside;

    wire wr      = sel & we;
    wire w_start = wr && addr == 8'h00;
    wire w_stop  = wr && addr == 8'h04;

    // not in the cycle of STOP (or of a new START): that job is over. A switch made there would come
    // after its own mode_clr and leave the system in HI mode through later jobs that do not overrun.
    assign overrun  = running && !overran && (elapsed == budget) && !w_stop && !w_start;
    assign mode_set = overrun && cfg[0];
    assign mode_clr = w_stop && cfg[1] && switched;
    assign lo_free  = cfg[3] && hi_quiet;
    assign la_mode  = cfg[3];
    assign lo_block = running ? cfg[2] && ((stalls + MARGIN > credit) || (pace != 0 && stalls > allow))
                              : outside && cfg[3];

    always @(posedge clk) begin
        if (reset) begin
            budget <= init_budget; cfg <= init_cfg;
            credit <= init_credit; pace <= init_pace;
            stalls <= 0; allow <= 0; pcnt <= 0;
            elapsed <= 0; overruns <= 0; running <= 1'b0;
            overran <= 1'b0; switched <= 1'b0;
`ifdef FPGA
            outside <= init_outside;
`else
            outside <= 1'b0;
`endif
        end else begin
            if (running) elapsed <= elapsed + 1;
            if (running && hi_wait) stalls <= stalls + 1;
            if (running && pace != 0) begin
                if (pcnt + 1 >= pace) begin pcnt <= 0; allow <= allow + 1; end
                else pcnt <= pcnt + 1;
            end
            if (overrun) begin
                overran  <= 1'b1;
                overruns <= overruns + 1;
                if (cfg[0]) switched <= 1'b1;
            end
            if (w_start) begin
                running <= 1'b1; elapsed <= 0; overran <= 1'b0; switched <= 1'b0;
                stalls <= 0; allow <= 0; pcnt <= 0;
            end
            if (w_stop) running <= 1'b0;
            if (wr && addr == 8'h08) budget <= wdata;
            if (wr && addr == 8'h0C) cfg    <= wdata[3:0];
            if (wr && addr == 8'h1C) credit <= wdata;
            if (wr && addr == 8'h20) pace   <= wdata;
            if (wr && addr == 8'h28) outside <= wdata[0];
        end
    end

    always @* begin
        case (addr)
            8'h08:   rdata = budget;
            8'h0C:   rdata = {28'd0, cfg};
            8'h1C:   rdata = credit;
            8'h20:   rdata = pace;
            8'h24:   rdata = stalls;
            8'h28:   rdata = {31'd0, outside};
            8'h10:   rdata = elapsed;
            8'h14:   rdata = overruns;
            8'h18:   rdata = {29'd0, switched, overran, running};
            default: rdata = 32'd0;
        endcase
    end
endmodule
