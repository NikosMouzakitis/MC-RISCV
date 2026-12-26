// mc_soc.v — the mixed-criticality SoC.
//
//   master 0 : RV32IM single-cycle core  = HI-criticality task
//              private local RAM (code, stack, private data), 1-cycle access
//   master 1..N-1 : traffic generators   = LO-criticality "memory hogs"
//   all masters -> mc_xbar with one bank: one mc_arbiter, one shared_mem (LAT cycles per access)
//
// HI core memory map
//   0x0000_0000 ..              local RAM, RAM_WORDS words (program loaded from hex)
//   0x1000_0000  w  putc        (byte -> testbench console)
//   0x1000_0004  w  halt        (end of simulation, value = exit code)
//   0x0200_0000  rw CLINT       (msip, mtimecmp, mtime: see clint.v)
//   0x1000_0008  w  report      (value -> testbench log, e.g. a job's cycles)
//   0x1000_000C  rw test_irq    (bit 0 drives the external interrupt line;
//                                a stand-in device for testing MEIP)
//   0x1100_0000  rw mc_regs     (arbiter policy, mode, budgets: see mc_regs.v)
//   0x1200_0000  rw budget_monitor (HI job budget C_LO, hardware mode switch)
//   0x2000_0000 .. 0x2000_FFFF  shared memory, HI region, 64 KB (via the arbiter)
//   0x2001_0000 + 0x1000*(i-1)   shared memory, region of LO master i
//
// Only shared-memory accesses go through the arbiter. Code fetch and stack
// stay local, as with a tightly-coupled memory (TCM) / scratchpad, so the
// core's timing is deterministic except for the shared accesses: every
// extra cycle we measure is interference from the shared bus.

module mc_soc #(
    parameter N         = 4,        // masters: 1 HI core + (N-1) LO generators
    parameter LAT       = 4,        // shared memory latency (cycles)
    parameter RAM_WORDS = 16384,    // local RAM of the HI core (64 KB)
    parameter BW        = 16,
    parameter PW        = 16,
    parameter LOOK      = LAT,      // lookahead window, instructions
    parameter LO_CORE   = 0,        // 1: master 1 is an LO core (lo_core_sys), not a traffic generator
    parameter LO_RAM_WORDS = 16384  // its local RAM (64 KB)
)(
    input               clk,
    input               reset,
    // ---- configuration applied at reset (testbench chooses per run) ----
    input  [1:0]        init_policy,
    input  [N-1:0]      init_crit,
    input  [PW-1:0]     init_period,
    input  [N*BW-1:0]   init_budget,
    input               init_mode,
    input               init_defer,       // arbiter: defer HI mode to the next period
    input  [31:0]       init_bm_budget,  // C_LO of the HI job, cycles
    input  [1:0]        init_la_pred,    // lookahead predictor: 0 straight-line, 1 lookahead2, 2 side table, 3 side table + interrupts
    input  [3:0]        init_bm_cfg,     // bit0 HW_SWITCH, bit1 AUTO_RETURN, bit2 CREDIT, bit3 LOOKAHEAD
    input  [31:0]       init_bm_credit,  // interference credit X, cycles
    input  [31:0]       init_bm_pace,    // credit pacing period (0 = off)
`ifdef FPGA
    input               init_bm_outside, // lookahead enforced outside the jobs too
`endif
    input  [N-1:0]      tg_en,       // bit i enables LO master i (bit 0 unused)
    input  [15:0]       tg_gap,      // idle cycles between LO accesses
    // ---- observation ----
    output              halted,
    output reg          io_valid,
    output reg [7:0]    io_char,
    output reg          rep_valid,
    output reg [31:0]   rep_data,
    output reg [31:0]   exit_code
`ifdef FPGA
    ,
    // ---- FPGA build: loader (only while reset) and observation ----
    input               ld_ram_we,       // local RAM word
    input               ld_st_we,        // side-table entry
    input               ld_sh_we,        // shared-memory word (clear / fill)
    input  [31:0]       ld_widx,
    input  [31:0]       ld_wdata,
    input  [1:0]        ld_wdata_hi,
    output [N-1:0]      obs_b_req,
    output [N-1:0]      obs_b_gnt,
    output [N-1:0]      obs_b_ack,
    output              obs_running,
    output              obs_hi_quiet,
    output              obs_take_irq,
    output              obs_irq_pending,
    output              obs_mret,
    output              obs_isr_take,    // an interrupt handler starts (Ibex: controller enters IRQ_TAKEN)
    output              obs_isr_end,     // Ibex: an instruction enters ID/EX (end of a handler after mret)
    output              obs_overrun,
    output              obs_mode,
    output              obs_lo_free,
    output [31:0]       obs_stalls,
    output [31:0]       obs_elapsed,
    // retired instruction (the stream of the tb's +COMMIT trace)
    output              obs_retire,
    output [31:0]       obs_pc,
    output [31:0]       obs_instr,
    output [4:0]        obs_rd,
    output [31:0]       obs_wval
`endif
);
    // shared memory: HI region 64 KB at 0x2000_0000 (room for benchmark data),
    // then 4 KB per LO generator. Power of two for the address mask.
    localparam HI_SH_WORDS = 16384;
    localparam SH_WORDS    = 32768;  // 128 KB >= 64 KB + 4 KB * (N-1)

    // ================= bus wires =================
    wire [N-1:0]    b_req, b_we, b_gnt, b_ack;
    wire [N*32-1:0] b_addr, b_wdata;
    wire [N*4-1:0]  b_be;
    wire [N*32-1:0] b_rdata;        // per master

    // ================= master 0: HI core =================
    wire [31:0] imem_addr, imem_rdata;
    wire        dmem_we, dmem_req, dmem_wr, dmem_wait;
    wire [31:0] dmem_addr, dmem_wdata, dmem_rdata;
    wire [3:0]  dmem_be;
    wire [31:0] pc_current;
    wire        core_halted;
    wire        irq_msip, irq_mtip, irq_meip;

`ifdef IBEX_CORE
    ibex_hi_core cpu(
`else
    riscv_core cpu(
`endif
        .clk(clk), .reset(reset),
        .imem_addr(imem_addr), .imem_rdata(imem_rdata),
        .dmem_we(dmem_we), .dmem_addr(dmem_addr),
        .dmem_wdata(dmem_wdata), .dmem_be(dmem_be), .dmem_rdata(dmem_rdata),
        .dmem_req(dmem_req), .dmem_wr(dmem_wr), .dmem_wait(dmem_wait),
        .irq_msip(irq_msip), .irq_mtip(irq_mtip), .irq_meip(irq_meip),
        .pc_current(pc_current), .irq_en(core_irq_en),
        .irq_handler(core_irq_handler), .irq_direct(core_irq_direct),
        .rf_we(rf_we), .rf_rd(rf_rd), .rf_wdata(rf_wdata),
`ifdef FPGA
`ifdef IBEX_CORE
        .la_valid(ibex_la_valid), .la_pc_next(la_pc_next), .obs_retire(obs_retire), .obs_pc(obs_pc), .obs_instr(obs_instr),
        .obs_rd(obs_rd), .obs_wval(obs_wval), .obs_take_irq(obs_take_irq),
        .obs_irq_pending(obs_irq_pending), .obs_mret(obs_mret), .obs_isr_take(obs_isr_take),
        .obs_isr_end(obs_isr_end),
`else
        .imem_addr_next(imem_addr_next), .obs_take_irq(obs_take_irq),
        .obs_irq_pending(obs_irq_pending), .obs_mret(obs_mret), .obs_stall(obs_stall),
`endif
`endif
        .halted(core_halted)
    );
`ifdef FPGA
`ifdef IBEX_CORE
    wire        ibex_la_valid;
    wire [31:0] la_pc_next;
`else
    wire [31:0] imem_addr_next;
    wire        obs_stall;
`endif
`endif

    // ---- request lookahead: next LOOK instructions from the local RAM ----
    // The window starts at the instruction that issues the data requests: on
    // the single-cycle core the fetched PC, on Ibex the instruction in ID/EX
    // (pc_id), which requests in its first cycle there (ibex_id_stage lsu_req).
`ifdef IBEX_CORE
    wire [31:0] la_pc = pc_current;
`ifdef FPGA
    wire        la_valid = ibex_la_valid;     // ID/EX empty (flushed): no claim
`else
    wire        la_valid = cpu.la_valid;      // ID/EX empty (flushed): no claim
`endif
`else
    wire [31:0] la_pc = imem_addr;
    wire        la_valid = 1'b1;
`endif
    wire core_irq_en, core_irq_direct, hi_quiet, hi_quiet1, hi_quiet2, hi_quiet3, hi_quiet4;
    wire [31:0] core_irq_handler;
    wire        rf_we;
    wire [4:0]  rf_rd;
    wire [31:0] rf_wdata;
`ifdef FPGA
`ifndef IBEX_CORE
    assign obs_retire = ~obs_stall;
    assign obs_pc     = imem_addr;
    assign obs_instr  = imem_rdata;
    assign obs_rd     = (rf_we && rf_rd != 5'd0) ? rf_rd : 5'd0;
    assign obs_wval   = rf_wdata;
    assign obs_isr_take = obs_take_irq;
    assign obs_isr_end  = 1'b0;
`endif
`endif
    genvar lk;
`ifdef FPGA
    // FPGA build: only LA-ST(+irq); LA1 and LA2 need LOOK and 2^LOOK-1 extra
    // read ports into the local RAM, which block RAM does not have
    assign hi_quiet1 = 1'b0;
`else
    wire [LOOK*32-1:0] la_win;
    generate for (lk = 0; lk < LOOK; lk = lk + 1) begin : g_la
        assign la_win[lk*32 +: 32] = ram[((la_pc >> 2) + lk) & (RAM_WORDS-1)];
    end endgenerate
    // the window must lie in the local RAM (Ibex starts in its boot ROM at 0xFFFFFFxx: no claim there)
    wire la_plain;
    lookahead #(.W(LOOK)) la(.win(la_win), .irq_en(core_irq_en), .hi_quiet(la_plain));
    assign hi_quiet1 = la_plain && la_pc <= (RAM_WORDS - LOOK) * 4;
`endif

    // ---- lookahead2: all paths + safe local pointers (one bit per register)
    //      and a copy of ra, both kept from the core's register write port ----
    localparam LA2_N = 2**LOOK - 1;
    localparam [31:0] LA2_LIMIT = 32'h1000_0000 - (LOOK + 1) * 2048;
    reg  [31:0] la_safe, la_ra;
    always @(posedge clk) begin
        if (reset) begin
            la_safe <= 32'd0; la_ra <= 32'd0;
        end else if (rf_we && rf_rd != 5'd0) begin
            la_safe[rf_rd] <= (rf_wdata < LA2_LIMIT);
            if (rf_rd == 5'd1) la_ra <= rf_wdata;
        end
    end
`ifdef FPGA
`define NO_LA2
`endif
`ifdef NO_LA2                            // no LA2 (its tree has 2^LOOK - 1 nodes): long windows, faster simulation
    assign hi_quiet2 = 1'b0;
`else
    wire [LA2_N*32-1:0] la2_addr, la2_word;
    generate for (lk = 0; lk < LA2_N; lk = lk + 1) begin : g_la2
        assign la2_word[lk*32 +: 32] = ram[la2_addr[lk*32+2 +: 30] & (RAM_WORDS-1)];
    end endgenerate
    lookahead2 #(.W(LOOK), .AW($clog2(RAM_WORDS * 4))) la2(.pc(la_pc), .irq_en(core_irq_en), .safe_in(la_safe),
        .ra_in(la_ra), .addr(la2_addr), .word(la2_word), .hi_quiet(hi_quiet2));
`endif

    // ---- side-table lookahead: one 33-bit entry per instruction word, made
    //      at link time (scripts/side_table.py), loaded by the testbench ----
`ifdef FPGA
    wire [33:0] st_entry, st_hentry;    // from fpga_local_mem (below)
`else
    /* verilator lint_off UNDRIVEN */   // a ROM: filled by the loader (testbench)
    reg  [33:0] stab [0:RAM_WORDS-1];
    /* verilator lint_on UNDRIVEN */
    wire [33:0] st_entry  = stab[(la_pc >> 2) & (RAM_WORDS-1)];
    wire [33:0] st_hentry = stab[(core_irq_handler >> 2) & (RAM_WORDS-1)];
`endif
    lookahead_st #(.IRQ(0)) la_st(.entry(st_entry), .hentry(st_hentry), .safe_in(la_safe),
        .irq_en(core_irq_en), .irq_direct(core_irq_direct), .hi_quiet(hi_quiet3));

    // with interrupts: the handler's offsets add to the window's, so its safe
    // bits use a limit of 2W+2 imm12 steps (scripts/side_table.py, LIMIT_IRQ)
    localparam [31:0] ST_LIMIT = 32'h1000_0000 - (2 * LOOK + 2) * 2048;
    reg  [31:0] st_safe;
    always @(posedge clk) begin
        if (reset) st_safe <= 32'd0;
        else if (rf_we && rf_rd != 5'd0) st_safe[rf_rd] <= (rf_wdata < ST_LIMIT);
    end
    lookahead_st #(.IRQ(1)) la_sti(.entry(st_entry), .hentry(st_hentry), .safe_in(st_safe),
        .irq_en(core_irq_en), .irq_direct(core_irq_direct), .hi_quiet(hi_quiet4));

    wire hi_quiet_la = la_valid & (init_la_pred == 2'd3 ? hi_quiet4 :
                      init_la_pred == 2'd2 ? hi_quiet3 :
                      init_la_pred == 2'd1 ? hi_quiet2 : hi_quiet1);

    wire bm_lo_block, bm_lo_free, bm_la_mode, bm_running;
    // ---- access interval prediction instead of the lookahead (baseline, aip.v;
    //      simulation only, off by default: the testbench sets aip_on, +AIP / +PRED) ----
    // It drives the same signal as the lookahead, so the arbiter and the monitor treat
    // both alike and `unsound` in the testbench counts its wrong predictions.
`ifdef FPGA
`ifdef NO_LOOKAHEAD       // timing comparison only (fpga/libero/run.sh, NOLA=1): synthesis removes the unit and the table
    assign hi_quiet = 1'b0;
`else
    assign hi_quiet = hi_quiet_la;
`endif
    wire       lo_block_x = bm_lo_block;
`else
    reg        aip_on;
    reg [1:0]  aip_mode;
    reg [15:0] aip_margin, aip_timeout;
    initial begin aip_on = 1'b0; aip_mode = 2'd0; aip_margin = 16'd0; aip_timeout = 16'hffff; end
    wire aip_ok;
    aip pred(.clk(clk), .reset(reset), .mode(aip_mode), .margin(aip_margin), .timeout(aip_timeout),
        .hit(b_req[0]), .ok(aip_ok));
    // AIP under the interference credit (+AIPCR, with CREDIT and LOOKAHEAD set in the monitor's CFG):
    // inside a job an LO access is granted only where the prediction says so AND credit is left, so the
    // waiting of the job is bounded like with the credit alone; aip_cr = 2 adds the grants of the
    // lookahead, which need no credit. Outside the jobs LO is free, as with the credit alone.
    reg [1:0]  aip_cr;
    initial aip_cr = 2'd0;
    assign hi_quiet = aip_cr != 2'd0 ? (aip_ok & ~bm_lo_block) | (aip_cr[1] & hi_quiet_la) :
                      aip_on ? aip_ok : hi_quiet_la;
    wire       lo_block_x = bm_lo_block | (aip_cr != 2'd0 & bm_running);
`endif

    wire is_shared;
    core_port port0(
        .clk(clk), .reset(reset),
        .dmem_req(dmem_req), .dmem_wr(dmem_wr), .dmem_addr(dmem_addr),
        .dmem_wdata(dmem_wdata), .dmem_be(dmem_be),
        .is_shared(is_shared), .dmem_wait(dmem_wait),
        .bus_req(b_req[0]), .bus_addr(b_addr[31:0]), .bus_we(b_we[0]),
        .bus_wdata(b_wdata[31:0]), .bus_be(b_be[3:0]),
        .bus_gnt(b_gnt[0]), .bus_ack(b_ack[0])
    );

    // ---- local RAM (code + stack), combinational read like the original soc.v ----
`ifdef FPGA
    wire [31:0] local_rdata;
`else
    reg [31:0] ram [0:RAM_WORDS-1];
    assign imem_rdata = ram[imem_addr[31:2] & (RAM_WORDS-1)];
`endif

    wire is_local = (dmem_addr < RAM_WORDS * 4);       // RAM_WORDS words from 0
    wire is_clint = (dmem_addr[31:16] == 16'h0200);
    wire is_io    = (dmem_addr[31:24] == 8'h10);
    wire is_mcreg = (dmem_addr[31:24] == 8'h11);
    wire is_bmon  = (dmem_addr[31:24] == 8'h12);
    wire [31:0] widx = dmem_addr[31:2] & (RAM_WORDS-1);

`ifdef FPGA
`ifdef IBEX_CORE
    // Ibex registers the fetched word itself (ibex_hi_core): port A reads at
    // the fetch address of this cycle, and the side-table entry of pc_id (a
    // register) is read at the negative edge
`ifdef ST_FULL      // both table entries at the positive edge (fpga_local_mem.v)
    fpga_local_mem #(.WORDS(RAM_WORDS), .ST_FULL(1)) lmem(
        .st_addr(la_pc_next),
`else
    fpga_local_mem #(.WORDS(RAM_WORDS), .ST_NEG(1)) lmem(
        .st_addr(la_pc),
`endif
        .clk(clk), .reset(reset),
        .fetch_addr_next(imem_addr), .fetch_data(imem_rdata), .st_entry(st_entry),
`else
`ifdef ST_FULL
    fpga_local_mem #(.WORDS(RAM_WORDS), .ST_FULL(1)) lmem(
`else
    fpga_local_mem #(.WORDS(RAM_WORDS)) lmem(
`endif
        .clk(clk), .reset(reset),
        .fetch_addr_next(imem_addr_next), .fetch_data(imem_rdata), .st_addr(imem_addr_next), .st_entry(st_entry),
`endif
        .d_addr(dmem_addr), .d_we(dmem_we && is_local), .d_be(dmem_be), .d_wdata(dmem_wdata),
        .d_rdata(local_rdata), .st_haddr(core_irq_handler), .st_hentry(st_hentry),
        .ld_ram_we(ld_ram_we), .ld_st_we(ld_st_we), .ld_widx(ld_widx), .ld_wdata(ld_wdata),
        .ld_wdata_hi(ld_wdata_hi), .ld_rdata()
    );
`else
    always @(posedge clk) begin
        if (dmem_we && is_local) begin
            if (dmem_be[0]) ram[widx][7:0]   <= dmem_wdata[7:0];
            if (dmem_be[1]) ram[widx][15:8]  <= dmem_wdata[15:8];
            if (dmem_be[2]) ram[widx][23:16] <= dmem_wdata[23:16];
            if (dmem_be[3]) ram[widx][31:24] <= dmem_wdata[31:24];
        end
    end
`endif

    // ---- CLINT: machine timer + software interrupt ----
    wire [31:0] clint_rdata;
    clint clint0(
        .clk(clk), .reset(reset), .sel(is_clint), .we(dmem_we),
        .addr(dmem_addr[15:0]), .wdata(dmem_wdata), .rdata(clint_rdata),
        .msip(irq_msip), .mtip(irq_mtip)
    );

    // ---- test device: software-controlled external interrupt line ----
    reg test_irq;
    assign irq_meip = test_irq;

    // ---- MC control registers ----
    wire [1:0]      cfg_policy;
    wire [N-1:0]    cfg_crit;
    wire [PW-1:0]   cfg_period;
    wire [N*BW-1:0] cfg_budget;
    wire            mode_set, mode_clr, mode;
    wire            sw_mode_set, sw_mode_clr;     // from software (mc_regs)
    wire            bm_mode_set, bm_mode_clr;     // from the budget monitor
    wire            bm_overrun;
    wire [31:0]     mcreg_rdata, bm_rdata;
    assign mode_set = sw_mode_set | bm_mode_set;
    assign mode_clr = (sw_mode_clr | bm_mode_clr) & ~mode_set;

    mc_regs #(.N(N), .BW(BW), .PW(PW)) regs(
        .clk(clk), .reset(reset),
        .sel(is_mcreg), .we(dmem_we), .addr(dmem_addr[7:0]),
        .wdata(dmem_wdata), .rdata(mcreg_rdata),
        .init_policy(init_policy), .init_crit(init_crit),
        .init_period(init_period), .init_budget(init_budget), .init_mode(init_mode),
        .policy(cfg_policy), .crit(cfg_crit), .period(cfg_period), .budget(cfg_budget),
        .mode_set(sw_mode_set), .mode_clr(sw_mode_clr), .mode(mode)
    );

    // ---- hardware budget monitor ----
    budget_monitor #(.MARGIN(LAT + 1)) bmon(
        .clk(clk), .reset(reset),
        .sel(is_bmon), .we(dmem_we), .addr(dmem_addr[7:0]),
        .wdata(dmem_wdata), .rdata(bm_rdata),
        .init_budget(init_bm_budget), .init_cfg(init_bm_cfg),
        .init_credit(init_bm_credit), .init_pace(init_bm_pace),
        .hi_wait(b_req[0] & ~b_gnt[0]), .lo_block(bm_lo_block),
        .hi_quiet(hi_quiet), .lo_free(bm_lo_free), .la_mode(bm_la_mode),
        .overrun(bm_overrun), .mode_set(bm_mode_set), .mode_clr(bm_mode_clr),
`ifdef FPGA
        .init_outside(init_bm_outside), .obs_stalls(obs_stalls), .obs_elapsed(obs_elapsed),
`endif
        .running(bm_running)
    );

    // ---- data read mux ----
    assign dmem_rdata = is_shared ? b_rdata[31:0] :
                        is_mcreg  ? mcreg_rdata :
                        is_bmon   ? bm_rdata    :
                        is_clint  ? clint_rdata :
                        (is_io && dmem_addr[7:0] == 8'h0C) ? {31'd0, test_irq} :
`ifdef FPGA
                        is_local  ? local_rdata : 32'd0;
`else
                        is_local  ? ram[widx] : 32'd0;
`endif

    // ---- MMIO: putc / halt / report ----
    reg halt_r;
    always @(posedge clk) begin
        if (reset) begin
            io_valid <= 0; io_char <= 0; rep_valid <= 0; rep_data <= 0;
            halt_r <= 0; exit_code <= 0; test_irq <= 0;
        end else begin
            io_valid  <= dmem_we && is_io && dmem_addr[7:0] == 8'h00;
            rep_valid <= dmem_we && is_io && dmem_addr[7:0] == 8'h08;
            if (dmem_we && is_io && dmem_addr[7:0] == 8'h00) io_char  <= dmem_wdata[7:0];
            if (dmem_we && is_io && dmem_addr[7:0] == 8'h08) rep_data <= dmem_wdata;
            if (dmem_we && is_io && dmem_addr[7:0] == 8'h0C) test_irq <= dmem_wdata[0];
            if (core_halted) halt_r <= 1'b1;
            else if (dmem_we && is_io && dmem_addr[7:0] == 8'h04) begin
                halt_r <= 1'b1; exit_code <= dmem_wdata;
            end
        end
    end
    assign halted = halt_r;

    // ================= masters 1..N-1: LO traffic generators =================
    // (master 1 is an LO core instead when LO_CORE = 1; tg_en[1] then enables it)
    wire [31:0] tg_done [1:N-1];
    wire        lo_rep_valid, lo_halted, lo_stalled;
    wire [31:0] lo_rep_data;
    genvar g;
    generate for (g = 1; g < N; g = g + 1) begin : lo
`ifndef FPGA
        if (LO_CORE != 0 && g == 1) begin : g_core
            lo_core_sys #(.RAM_WORDS(LO_RAM_WORDS)) lc(
                .clk(clk), .reset(reset), .en(tg_en[g]),
                .bus_req(b_req[g]), .bus_addr(b_addr[g*32 +: 32]), .bus_we(b_we[g]),
                .bus_wdata(b_wdata[g*32 +: 32]), .bus_be(b_be[g*4 +: 4]),
                .bus_gnt(b_gnt[g]), .bus_ack(b_ack[g]), .bus_rdata(b_rdata[g*32 +: 32]),
                .rep_valid(lo_rep_valid), .rep_data(lo_rep_data), .halted(lo_halted), .stalled(lo_stalled)
            );
            assign tg_done[g] = 32'd0;
        end else
`endif
        begin : g_tg
            traffic_gen #(.BASE(32'h2000_0000 + HI_SH_WORDS * 4 + (g - 1) * 32'h1000), .WORDS(1024)) tg(
                .clk(clk), .reset(reset), .en(tg_en[g]), .gap(tg_gap), .burst(16'd1), .lock(),
                .req(b_req[g]), .addr(b_addr[g*32 +: 32]), .we(b_we[g]),
                .wdata(b_wdata[g*32 +: 32]), .be(b_be[g*4 +: 4]),
                .gnt(b_gnt[g]), .ack(b_ack[g]), .rdata(b_rdata[g*32 +: 32]),
                .done_cnt(tg_done[g])
            );
        end
    end endgenerate
    generate if (LO_CORE == 0) begin : g_nolo
        assign lo_rep_valid = 1'b0; assign lo_rep_data = 32'd0; assign lo_halted = 1'b0; assign lo_stalled = 1'b0;
    end endgenerate

    // ================= arbiter + shared memory =================
    localparam    NB = 1, BANK_SHIFT = 17;
    wire          mode_x, lo_on_bus;
    wire [NB-1:0]   bank_busy;
    wire [NB*8-1:0] bank_owner;
    assign mode = mode_x;
    mc_xbar #(.N(N), .NB(NB), .LAT(LAT), .BW(BW), .PW(PW), .WORDS(SH_WORDS), .BANK_SHIFT(BANK_SHIFT)) xbar(
        .clk(clk), .reset(reset),
        .req(b_req), .addr(b_addr), .we(b_we), .wdata(b_wdata), .be(b_be),
        .gnt(b_gnt), .ack(b_ack), .rdata(b_rdata),
        .cfg_policy(cfg_policy), .cfg_crit(cfg_crit), .cfg_period(cfg_period),
        .cfg_budget(cfg_budget), .cfg_defer(init_defer), .lo_block(lo_block_x),
        .la_mode(bm_la_mode), .mode_set(mode_set), .mode_clr(mode_clr), .mode(mode_x),
        .lo_free_bank(bm_lo_free),
        .lock({N{1'b0}}), .req_en({NB*N{1'b1}}),
        .bank_busy(bank_busy), .bank_owner(bank_owner), .lo_on_bus(lo_on_bus)
`ifdef FPGA
        , .ld_we(ld_sh_we), .ld_widx(ld_widx), .ld_wdata(ld_wdata)
`endif
    );

`ifdef FPGA
    assign obs_b_req = b_req; assign obs_b_gnt = b_gnt; assign obs_b_ack = b_ack;
    assign obs_running = bm_running; assign obs_hi_quiet = hi_quiet;
    assign obs_overrun = bm_overrun; assign obs_mode = mode; assign obs_lo_free = bm_lo_free;
`endif
endmodule
