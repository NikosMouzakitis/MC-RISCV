// la_st_props.vh -- what scripts/formal_la_st.py proves of the lookahead unit. The script puts this text at the
// end of a copy of rtl/mc_soc.v, so the names are those of the platform. Only outputs of internal state are added
// to the design (names f_*). In every clock cycle outside reset:
//     hi_quiet  =  the defined condition, on the VALUES in the core's registers and the table words
//                  that belong to the PC of this cycle and to the handler address of this cycle.
// Free (any value in any cycle): the bus, the memories' contents, the table, the peripherals, the interrupt lines.
    // Every run starts with a reset of three clock cycles. Where both clock edges are used (F_HALF: FPGA, clock gate of Ibex), a step of the proof is half a
    // cycle, and the first edge is not a real one, because Yosys lets the values before it be anything.
`ifdef F_HALF
    reg [2:0] f_n = 3'd0;
    reg       f_c;
    always @($global_clock) begin f_c <= clk; if (f_n != 3'd6) f_n <= f_n + 3'd1; end
    always @* assume (clk != f_c);
    // the reset and the loader change only at the rising edge, as the registers that drive them
    wire [67:0] f_in = {reset,
`ifdef FPGA
        ld_st_we, ld_widx, ld_wdata, ld_wdata_hi
`else
        1'b0, 32'd0, 32'd0, 2'd0
`endif
        };
    reg  [67:0] f_inq;
    always @($global_clock) f_inq <= f_in;
    always @* if (f_n != 3'd0 && !(clk && !f_c)) assume (f_in == f_inq);
    wire f_init = f_n != 3'd6;
`else
    reg [1:0] f_n = 2'd0;
    always @(posedge clk) if (f_n != 2'd3) f_n <= f_n + 2'd1;
    wire f_init = f_n != 2'd3;
`endif
`ifndef FPGA
    always @(posedge clk) if (f_tw) stab[f_ta] <= f_td; // any table, also one that changes
`endif
    always @* if (f_init) assume (reset);
    // a reset lasts at least two clock cycles (on the FPGA, Ibex enters and leaves its reset one cycle after the platform)
    reg f_r1, f_r2;
    always @(posedge clk) begin f_r1 <= reset; f_r2 <= f_r1; end
    always @* if (!f_init && !reset && f_r1) assume (f_r2);

    // registers written since the reset; before that a register counts as unsafe
    reg [31:0] f_w;
    always @(posedge clk) if (reset) f_w <= 32'd0; else if (rf_we && rf_rd != 5'd0) f_w[rf_rd] <= 1'b1;
    localparam [32:0] F_LIM  = 33'h1000_0000 - (LOOK + 1) * 2048;          // limit of a safe local pointer
    localparam [32:0] F_LIMI = 33'h1000_0000 - (2 * LOOK + 2) * 2048;      // the lower one, with interrupts
    wire [31:0] f_s, f_si;                              // register r holds a safe local pointer
    genvar fr;
    generate for (fr = 0; fr < 32; fr = fr + 1) begin : f_g
        assign f_s[fr]  = f_w[fr] && {1'b0, f_regs[32*fr +: 32]} < F_LIM;
        assign f_si[fr] = f_w[fr] && {1'b0, f_regs[32*fr +: 32]} < F_LIMI;
    end endgenerate

    // the table words of this PC and of this handler address, read from the table itself
    wire [33:0] f_e, f_h;
`ifdef FPGA
    assign f_e = f_tab_e, f_h = f_tab_h;
    // the loader writes only while the core is in reset, and stops one cycle before the reset ends
    reg f_ldq = 1'b0;
    always @(posedge clk) f_ldq <= ld_st_we;
    always @* if (!reset) assume (!ld_st_we && !f_ldq);
`else
    assign f_e = stab[(la_pc >> 2) & (RAM_WORDS-1)], f_h = stab[(core_irq_handler >> 2) & (RAM_WORDS-1)];
`endif

    // q and every register of the mask safe
    wire f_win  = f_e[32] && (f_e[31:0] & f_s)  == f_e[31:0];
    wire f_wini = f_e[32] && (f_e[31:0] & f_si) == f_e[31:0];
    wire f_hnd  = core_irq_direct && f_e[33] && f_h[32] && (f_h[31:0] & f_si) == f_h[31:0];
    wire f_st   = la_valid && !core_irq_en && f_win;                       // LA-ST
    wire f_sti  = la_valid && f_wini && (!core_irq_en || f_hnd);           // LA-ST+irq
    reg [31:0] f_hq;                                    // handler address one cycle ago
    always @(posedge clk) f_hq <= core_irq_handler;
`ifdef ST_FULL                                          // the handler's word counts one cycle after its address changed
    wire f_same = f_hq == core_irq_handler;
`else
    wire f_same = 1'b1;
`endif
    always @(posedge clk) if (!f_init && !reset) begin
        assert (la_safe == f_s);                        // the safe bits tell the truth
        assert (st_safe == f_si);
        assert (st_entry == f_e);                       // the right table words are read
        assert (!f_same || st_hentry == f_h);
        if (init_la_pred == 2'd2) assert (hi_quiet_la == f_st);
        if (init_la_pred == 2'd3) assert (!hi_quiet_la || f_sti);          // never quiet without reason
        if (init_la_pred == 2'd3 && f_same) assert (hi_quiet_la == f_sti);
`ifdef FPGA
        assert (hi_quiet == hi_quiet_la);
`endif
    end
