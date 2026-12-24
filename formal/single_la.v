// single_la.v -- formal model of the single-core platform's admission, on the real
// arbiter (rtl/mc_arbiter.v), budget monitor (rtl/budget_monitor.v) and memory
// (rtl/shared_mem.v), connected as in rtl/mc_soc.v: master 0 is the HI core, masters
// 1..3 are LO masters, policy MC (round robin), lookahead on.
//
// Everything is free (any HI requests, any LO requests, any job starts and ends) except
// ASSUMED: (C) the lookahead contract, quiet in cycle t -> no HI request in t .. t+LAT-1
//              (the side table and the core; not proven here)
//          (P) the core port: a HI request is held until its grant, and the next one comes
//              only after the ack; START is a store of the HI core to a private address,
//              so no shared request comes with it.
// MODE 0, lookahead only (credit 0, inside a job). Copy B is the same without LO masters.
//          PROVEN: every HI request gets the same grant and ack in the same cycle in both.
//          (P) is not used.
// MODE 1, credit X (any value, fixed at reset) with lookahead. PROVEN: in a job the HI
//          core waits at most max(X - 1, LAT - 1) cycles; LAT - 1 is the LO access that was
//          in flight when the job started.
// MODE 2, switch at C_LO (any value) with lookahead. PROVEN: from the first cycle in HI
//          mode to the end of the job the HI core waits at most LAT - 1 cycles.
// Must be refuted: MUT_WINDOW (contract one cycle too short), MUT_NOBLOCK (MODE 0 without
// blocking), MUT_BOUND (each bound of MODE 1 and 2 one cycle lower), MUT_MARGIN (MODE 1,
// the monitor's margin two cycles smaller), COVER (LO and HI accesses follow each other).
module single_la #(
    parameter LAT  = 4,
    parameter MODE = 0
)(
    input         clk,
    input         hreq_i,
    input         quiet,
    input  [2:0]  lreq,
    input         start,
    input         stop,
    input  [15:0] x_i
);
    localparam N = 4;
    integer i;
    reg init = 1'b1;
    always @(posedge clk) init <= 1'b0;
    wire reset = init;
    reg [15:0] X;                            // the credit or C_LO of this run
    always @(posedge clk) if (reset) X <= x_i;

    // (C)
    reg [5:0] left;
`ifdef MUT_WINDOW
    localparam PROMISE = LAT - 2;
`else
    localparam PROMISE = LAT - 1;
`endif
    initial left = 0;
    always @(posedge clk) if (reset) left <= 0; else if (quiet) left <= PROMISE; else if (left != 0) left <= left - 1'b1;
    wire hreq = hreq_i;
    always @* assume (!(hreq && (quiet || left != 0)));

    wire [N-1:0] gA, gB, kA, kB;
    // (P)
    reg out, held;                           // an access is in flight / a request waits
    initial begin out = 0; held = 0; end
    always @(posedge clk) if (reset) begin out <= 0; held <= 0; end else begin
        if (gA[0]) out <= 1'b1; else if (kA[0]) out <= 1'b0;
        held <= hreq & ~gA[0];
    end
    generate if (MODE != 0) begin : g_p
        always @* begin
            assume (!(out && hreq));
            assume (!(held && !hreq));
            assume (!((start || stop) && (hreq || out)));
            assume (!(start && stop));
        end
    end endgenerate

    // the monitor, driven through its registers
    wire bm_block, bm_free, bm_la, bm_set, bm_clr, running;
    localparam [3:0] CFG = MODE == 2 ? 4'b1011 : 4'b1100;
`ifdef MUT_MARGIN
    localparam MARGIN = LAT - 1;
`else
    localparam MARGIN = LAT + 1;
`endif
    // the reset value of a register is the input in the reset cycle
    budget_monitor #(.MARGIN(MARGIN)) mon(.clk(clk), .reset(reset), .sel(start | stop), .we(1'b1), .addr(start ? 8'h00 : 8'h04),
        .wdata(32'd0), .rdata(), .init_budget(MODE == 2 ? {16'd0, x_i} : 32'hffffffff), .init_cfg(CFG),
        .init_credit(MODE == 1 ? {16'd0, x_i} : 32'd0), .init_pace(32'd0), .hi_wait(hreq & ~gA[0]), .lo_block(bm_block),
        .hi_quiet(quiet), .lo_free(bm_free), .la_mode(bm_la), .overrun(), .mode_set(bm_set), .mode_clr(bm_clr), .running(running));
`ifdef MUT_NOBLOCK
    wire block = 1'b0;
`else
    wire block = MODE == 0 ? 1'b1 : bm_block;      // MODE 0: a job with credit 0
`endif

    wire mA, mB, aA, aB;
    mc_arbiter #(.N(N)) A(.clk(clk), .reset(reset), .req({lreq, hreq}), .addr({(N*32){1'b0}}), .we({N{1'b0}}), .wdata({(N*32){1'b0}}), .be({(N*4){1'b0}}),
        .gnt(gA), .ack(kA), .rdata(), .m_req(mA), .m_addr(), .m_we(), .m_wdata(), .m_be(), .m_ack(aA), .m_rdata(32'd0),
        .cfg_policy(2'd2), .cfg_crit(4'b0001), .cfg_period(16'd0), .cfg_budget({(N*16){1'b0}}), .cfg_defer(1'b0), .lo_block(block),
        .lo_free(bm_free), .la_mode(bm_la), .mode_set(bm_set), .mode_clr(bm_clr & ~bm_set), .lock(4'd0), .mode(), .period_tick(), .budget_left());
    mc_arbiter #(.N(N)) B(.clk(clk), .reset(reset), .req({3'b000, hreq}), .addr({(N*32){1'b0}}), .we({N{1'b0}}), .wdata({(N*32){1'b0}}), .be({(N*4){1'b0}}),
        .gnt(gB), .ack(kB), .rdata(), .m_req(mB), .m_addr(), .m_we(), .m_wdata(), .m_be(), .m_ack(aB), .m_rdata(32'd0),
        .cfg_policy(2'd2), .cfg_crit(4'b0001), .cfg_period(16'd0), .cfg_budget({(N*16){1'b0}}), .cfg_defer(1'b0), .lo_block(1'b0),
        .lo_free(1'b0), .la_mode(1'b0), .mode_set(1'b0), .mode_clr(1'b0), .lock(4'd0), .mode(), .period_tick(), .budget_left());
    shared_mem #(.WORDS(2), .LAT(LAT)) memA(.clk(clk), .reset(reset), .req(mA), .addr(32'd0), .we(1'b0), .wdata(32'd0), .be(4'd0), .ack(aA), .rdata());
    shared_mem #(.WORDS(2), .LAT(LAT)) memB(.clk(clk), .reset(reset), .req(mB), .addr(32'd0), .we(1'b0), .wdata(32'd0), .be(4'd0), .ack(aB), .rdata());

    reg [1:0] seen = 0;
    always @(posedge clk) if (reset) seen <= 0; else begin
        if (seen == 0 && gA[0]) seen <= 1;
        if (seen == 1 && |gA[3:1]) seen <= 3;
    end
    // MODE 2: cycles the HI core waited in HI mode in this job
    reg [31:0] sh; initial sh = 0;
    always @(posedge clk) if (reset || start || !f_modeA) sh <= 0; else if (running && hreq && !gA[0]) sh <= sh + 1;

`ifdef MUT_BOUND
    localparam D = 1;
`else
    localparam D = 0;
`endif
    wire [31:0] xb = {16'd0, X} > LAT ? {16'd0, X} - 1 : LAT - 1;       // max(X - 1, LAT - 1)
    wire        loA = f_busyA && f_ownA != 0;
    always @* if (!reset) begin
`ifdef COVER
        assert (!(seen == 2'd3 && gA[0]));
`endif
        assert (f_busyA == f_mA && f_busyB == f_mB);
        assert (f_cntA < LAT && f_cntB < LAT);
        assert (f_ownA < N && !f_rsvA && !f_rsvB && !f_pendA && !f_pendB);
        assert (left <= PROMISE);
        assert (f_cfg == CFG);
        if (MODE == 0) begin
            assert (gA[0] == gB[0] && kA[0] == kB[0]);
            assert (!(hreq && loA && !aA));                  // never waits for an LO access
            assert (!f_modeA && !f_modeB);
            assert (!f_busyB || (f_busyA && f_ownA == 0 && f_ownB == 0 && f_cntA == f_cntB));
            assert (!f_busyA || f_ownA != 0 || f_busyB);
            assert (!loA || left >= f_cntA);
        end else begin
            assert (out == (f_busyA && f_ownA == 0));
        end
        if (MODE == 1) begin
            assert (f_credit == {16'd0, X} && !f_modeA);
            assert (!running || f_stalls + D <= xb);
            assert (!(running && loA) || left >= f_cntA || f_stalls + f_cntA <= xb);
        end
        if (MODE == 2) begin
            assert (!running || sh + D <= LAT - 1);
            assert (!(running && f_modeA && loA) || left >= f_cntA || sh + f_cntA <= LAT - 1);
        end
    end
endmodule
