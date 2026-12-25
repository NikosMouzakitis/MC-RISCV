// tb_mc_soc.v — runs the HI program on mc_soc against LO traffic and measures.
//
// Run-time options (plusargs), all optional:
//   +HEX=sw/hi_task.hex   program for the HI core
//   +POLICY=n             0 RR, 1 FP, 2 MC, 3 MC with FP selection (default 0)
//   +PERIOD=n             MC regulation period in cycles, 0 = off (default 100)
//   +BUDGET=n             grants per period for each LO master    (default 4)
//   +DEFER=1              HI mode starts only at the next regulation period (Awan)
//   +HIBUDGET=q           also regulate the HI core with budget q (Yao/SCE model:
//                         every core regulated); default: HI core unregulated
//   +MODE=n               start in LO (0) or HI (1) mode           (default 0)
//   +LO=mask              enabled LO masters, bit i = master i     (default 14 = all 3)
//   +GAP=n                idle cycles between LO accesses          (default 0)
//   +CLO=n                HI job budget C_LO for the budget monitor (default: none)
//   +BMCFG=n              monitor cfg: 1 HW_SWITCH, 2 AUTO_RETURN, 4 CREDIT, 8 LOOKAHEAD (default 0 = observe only)
//   +LAOUT                lookahead (BMCFG 8) enforced between the jobs too, from reset on: the HI core is never delayed
//   +LAPRED=n             lookahead predictor: 0 LA1, 1 LA2, 2 LA-ST, 3 LA-ST+irq (2 and 3 need +STAB)
//   +STAB=file            side table (scripts/side_table.py)
//   +AIP=n +AIPM=m +PRED=t  access interval prediction instead of the lookahead (rtl/aip.v)
//   +LOHEX=file           program of the LO core (LO_CORE = 1)
//   +CREDIT=x             interference credit, cycles of HI bus wait per job (with BMCFG bit 2)
//   +PACE=r               credit pacing: +1 allowance every r cycles (0 = off)
//   +TRACE=file           per-cycle bus trace (cycle,owner,mode,job_running)
//   +LATLOG=file          one line per bus access (master,latency)
//   +COMMIT=file          one line per retired instruction: pc instr rd value (for scripts/iss.py)
//   +ACCTRACE=file        one line per HI shared-bus request cycle in a job: job,cycle,addr
//   +PCTRACE=file         per cycle inside HI jobs: pc,first (1st cycle of the instruction),hi_req
//   +MAXCYC=n             simulation timeout                       (default 2000000)
//   +VCD                  dump build/mc_soc.vcd
// Compile-time: LAT (shared memory latency), via -P tb_mc_soc.LAT=n
//
// Output: the program's console text, a per-master bus table, and one line
//   RESULT key=value ...   (parsed by scripts/sweep.py)
`timescale 1ns/1ps
module tb_mc_soc;
    parameter LAT = 4;
    parameter LOOK = LAT;               // lookahead window (mutation tests override)
    parameter LO_CORE = 0;              // 1: master 1 is an LO core (+LOHEX=program)
    localparam N = 4, BW = 16, PW = 16, RAM_WORDS = 32768;

    reg clk = 0, reset = 1;
    always #5 clk = ~clk;

    integer policy, period, budget, mode, lo_mask, gap, maxcyc, clo, bmcfg, lapred;
    reg [8*256-1:0] hexfile, tracefile, latfile, stabfile;
    integer ftrace = 0, flat = 0, fpc = 0, fcommit = 0;
    reg [8*256-1:0] pcfile;

    reg  [1:0]      init_policy;
    reg  [PW-1:0]   init_period;
    reg  [N*BW-1:0] init_budget;
    reg  [N-1:0]    init_crit = 4'b0001;
    integer         hibudget, defer, credit, pace;
    reg             init_mode;
    reg  [N-1:0]    tg_en;
    reg  [15:0]     tg_gap;
    integer         aipv;

    wire halted, io_valid, rep_valid;
    wire [7:0] io_char; wire [31:0] rep_data, exit_code;

    mc_soc #(.N(N), .LAT(LAT), .RAM_WORDS(RAM_WORDS), .BW(BW), .PW(PW), .LOOK(LOOK), .LO_CORE(LO_CORE)) dut(
        .clk(clk), .reset(reset),
        .init_policy(init_policy), .init_crit(init_crit), .init_period(init_period),
        .init_budget(init_budget), .init_mode(init_mode), .init_defer(defer[0]),
        .init_bm_budget(clo), .init_bm_cfg(bmcfg[3:0]), .init_la_pred(lapred[1:0]),
        .init_bm_credit(credit), .init_bm_pace(pace),
        .tg_en(tg_en), .tg_gap(tg_gap),
        .halted(halted), .io_valid(io_valid), .io_char(io_char),
        .rep_valid(rep_valid), .rep_data(rep_data), .exit_code(exit_code)
    );

    // ---------------- console + job reports ----------------
    integer jobs = 0, job_max = 0, job_min = 32'h7fffffff, job_sum = 0;
    integer acc_at_rep = 0, job_acc = 0;   // HI shared accesses since the previous job report
    integer acc_in = 0, acc_in_at_rep = 0, job_acc_in = 0;   // ... inside the last job only (bm_running)
    always @(posedge clk) begin
        if (io_valid) $write("%c", io_char);
        if (rep_valid) begin
            job_acc = acc[0] - acc_at_rep; acc_at_rep = acc[0];
            job_acc_in = acc_in - acc_in_at_rep; acc_in_at_rep = acc_in;
            jobs = jobs + 1; job_sum = job_sum + rep_data;
            if (rep_data > job_max) job_max = rep_data;
            if (rep_data < job_min) job_min = rep_data;
        end
    end

    // ---------------- bus monitor: latency of every access ----------------
    // latency = cycles from the first cycle a master requests to its ack,
    // inclusive. With no contention a core access takes LAT + 1.
    integer acc[0:N-1], lat_max[0:N-1], lat_min[0:N-1], open[0:N-1], m;
    reg signed [63:0] lat_sum[0:N-1], start[0:N-1];
    reg signed [63:0] cyc = 0;        // 64 bits, like every time stamp taken from it: a run may exceed 2^31 cycles
    reg [63:0] cyc64 = 0, maxcyc64;   // run length
    always @(negedge clk) if (!reset) begin
        for (m = 0; m < N; m = m + 1) begin
            if (open[m] && dut.b_ack[m]) begin
                acc[m] = acc[m] + 1;
                if (m == 0 && dut.bm_running) acc_in = acc_in + 1;
                lat_sum[m] = lat_sum[m] + (cyc - start[m] + 1);
                if (cyc - start[m] + 1 > lat_max[m]) lat_max[m] = cyc - start[m] + 1;
                if (cyc - start[m] + 1 < lat_min[m]) lat_min[m] = cyc - start[m] + 1;
                if (flat) $fdisplay(flat, "%0d,%0d", m, cyc - start[m] + 1);
                open[m] = 0;
            end
            if (!open[m] && dut.b_req[m]) begin open[m] = 1; start[m] = cyc; end
        end
    end

    // ---------------- mode-switch measurement ----------------
    // t_ovr     : cycle the monitor detects the overrun (elapsed == C_LO)
    // sw_lat    : t_ovr -> first cycle the arbiter is in HI mode
    // iso_lat   : t_ovr -> first cycle in HI mode with no LO transfer on the bus
    //             (= HI task fully isolated from here on)
    reg signed [63:0] t_ovr = -1;
    integer ovr = 0, sw_lat_max = -1, iso_lat_max = -1, lo_in_hi = 0;
    integer switches = 0, got_mode, got_iso;
    reg mode_q = 0;
    wire lo_on_bus = dut.lo_on_bus;
    always @(negedge clk) if (!reset) begin
        if (dut.bm_overrun) begin ovr = ovr + 1; t_ovr = cyc; got_mode = 0; got_iso = 0; end
        if (dut.mode && !mode_q) switches = switches + 1;
        mode_q = dut.mode;
        if (t_ovr >= 0 && dut.mode && !got_mode) begin
            got_mode = 1;
            if (cyc - t_ovr > sw_lat_max) sw_lat_max = cyc - t_ovr;
        end
        if (t_ovr >= 0 && dut.mode && !lo_on_bus && !got_iso) begin
            got_iso = 1;
            if (cyc - t_ovr > iso_lat_max) iso_lat_max = cyc - t_ovr;
        end
        if (dut.mode && (dut.b_gnt & 4'b1110) != 0 && dut.cfg_policy[1]) lo_in_hi = lo_in_hi + 1;
        if (ftrace) $fdisplay(ftrace, "%0d,%0d,%0d,%0d", cyc,
                              dut.bank_busy[0] ? $signed({24'd0, dut.bank_owner[7:0]}) : -32'sd1, dut.mode, dut.bm_running);
    end

    // ---------------- interrupt masking ----------------
    // masked_max : longest stretch, inside a HI job, with mstatus.MIE = 0
    //              (critical sections + handlers): the time a software
    //              monitor can be kept from running
    // leak_max   : most LO bus grants between an overrun and HI mode
    //              (interference the monitor let through after C_LO)
    // missed     : overruns where the job ended before HI mode arrived
    integer masked = 0, masked_max = 0, leak = 0, leak_max = 0, missed = 0;
    reg     run_q = 0;
    always @(negedge clk) if (!reset) begin
        if (dut.bm_running && !dut.core_irq_en) begin
            masked = masked + 1;
            if (masked > masked_max) masked_max = masked;
        end else masked = 0;
        if (dut.bm_overrun) leak = 0;
        else if (t_ovr >= 0 && !got_mode && dut.bm_running && (dut.b_gnt & 4'b1110) != 0) begin
            leak = leak + 1;
            if (leak > leak_max) leak_max = leak;
        end
        if (run_q && !dut.bm_running && t_ovr >= 0 && !got_mode) begin
            missed = missed + 1; got_mode = 1;       // job over, HI mode never came
        end
        run_q = dut.bm_running;
    end

    // CRC-32 (IEEE 802.3, reflected, as zlib.crc32) of one 32-bit word, least
    // significant byte first
    function [31:0] crc32_w(input [31:0] c, input [31:0] w);
        integer b;
        begin
            crc32_w = c;
            for (b = 0; b < 32; b = b + 1)
                crc32_w = (crc32_w >> 1) ^ ((crc32_w[0] ^ w[b]) ? 32'hEDB88320 : 32'd0);
        end
    endfunction
    function [31:0] crc32_rec(input [31:0] c, input [31:0] pc, input [31:0] ins, input [4:0] rd, input [31:0] v);
        crc32_rec = crc32_w(crc32_w(crc32_w(crc32_w(c, pc), ins), {27'd0, rd}), rd != 5'd0 ? v : 32'd0);
    endfunction

    // execution signature (crc in the RESULT line): CRC-32 over the stream of
    // the +COMMIT trace, (pc, instr, rd, value if rd != 0) per retired
    // instruction; the FPGA build computes the same in hardware (rtl/fpga/mc_meas.v)
    reg [31:0] crc_q = 32'hFFFFFFFF;
`ifdef IBEX_CORE
    always @(negedge clk) if (!reset && dut.cpu.rv_valid && dut.cpu.rv_pc[31:8] != 24'hFFFFFF)
        crc_q = crc32_rec(crc_q, dut.cpu.rv_pc, dut.cpu.rv_insn, dut.cpu.rv_rd, dut.cpu.rv_wdata);
`else
    always @(negedge clk) if (!reset && !dut.cpu.stall)
        crc_q = crc32_rec(crc_q, dut.cpu.pc, dut.cpu.instr,
                          (dut.cpu.reg_we && dut.cpu.rd != 0) ? dut.cpu.rd : 5'd0, dut.cpu.wb_data);
`endif

    // retired instruction: the cycle it is not stalled (no interrupts in these runs)
`ifdef IBEX_CORE
    // Ibex: from the RVFI retirement port (an interrupted instruction is not
    // listed, unlike on the single-cycle core)
    always @(negedge clk) if (!reset && fcommit && dut.cpu.rv_valid && dut.cpu.rv_pc[31:8] != 24'hFFFFFF)  // skip boot ROM
        $fdisplay(fcommit, "%h %h %0d %h", dut.cpu.rv_pc, dut.cpu.rv_insn,
                  dut.cpu.rv_rd, dut.cpu.rv_rd != 0 ? dut.cpu.rv_wdata : 32'h0);
`else
    always @(negedge clk) if (!reset && fcommit && !dut.cpu.stall)
        $fdisplay(fcommit, "%h %h %0d %h", dut.cpu.pc, dut.cpu.instr,
                  (dut.cpu.reg_we && dut.cpu.rd != 0) ? dut.cpu.rd : 0, dut.cpu.wb_data);
`endif

    // interrupt handlers inside HI jobs: cycles from the interrupt (the
    // cancelled instruction's cycle) to the handler's mret, inclusive, and the
    // HI shared accesses completed meanwhile; maxima over the run
    reg signed [63:0] isr_t0 = -1;    // -1: no handler is running
    integer isr_acc0 = 0, isr_cyc_max = 0, isr_acc_max = 0;
`ifndef IBEX_CORE
    always @(negedge clk) if (!reset && dut.bm_running) begin
        if (isr_t0 < 0 && dut.cpu.take_irq) begin isr_t0 = cyc; isr_acc0 = acc[0]; end
        else if (isr_t0 >= 0 && dut.cpu.is_mret && !dut.cpu.stall) begin
            if (cyc - isr_t0 + 1 > isr_cyc_max) isr_cyc_max = cyc - isr_t0 + 1;
            if (acc[0] - isr_acc0 > isr_acc_max) isr_acc_max = acc[0] - isr_acc0;
            isr_t0 = -1;
        end
    end
`else
    // Ibex: from the cycle the controller decides to take the interrupt
    // (ctrl_fsm_ns = IRQ_TAKEN = 7; the interrupted instruction is killed) to
    // the cycle before the interrupted task's next instruction enters ID after
    // the handler's mret (so the flush and refetch after mret are included;
    // RVFI reports mret one cycle after it completes, before that refetch ends)
    reg isr_mret = 0;
    always @(negedge clk) if (!reset && dut.bm_running) begin
        if (isr_t0 < 0 && dut.cpu.u_top.u_ibex_core.id_stage_i.controller_i.ctrl_fsm_cs != 4'd7
                       && dut.cpu.u_top.u_ibex_core.id_stage_i.controller_i.ctrl_fsm_ns == 4'd7) begin
            isr_t0 = cyc; isr_acc0 = acc[0]; isr_mret = 0;
        end else if (isr_t0 >= 0 && !isr_mret && dut.cpu.rv_valid && dut.cpu.rv_insn == 32'h3020_0073)
            isr_mret = 1;
        else if (isr_t0 >= 0 && isr_mret && dut.cpu.u_top.u_ibex_core.instr_new_id) begin
            if (cyc - isr_t0 > isr_cyc_max) isr_cyc_max = cyc - isr_t0;
            if (acc[0] - isr_acc0 > isr_acc_max) isr_acc_max = acc[0] - isr_acc0;
            isr_t0 = -1; isr_mret = 0;
        end
    end
`endif

    always @(negedge clk) if (!reset && fpc && dut.bm_running)
`ifdef IBEX_CORE
        $fdisplay(fpc, "%0h,%0d,%0d", dut.cpu.pc_current, 1, dut.b_req[0]);
`else
        $fdisplay(fpc, "%0h,%0d,%0d", dut.cpu.pc, !dut.cpu.stalled_q, dut.b_req[0]);
`endif

    // ---------------- interference credit ----------------
    // lo_job      : LO grants inside HI jobs (useful LO work kept), summed
    // lo_job_min  : fewest LO grants in one job
    // lo_wait_max : longest a LO master waited for the bus inside a HI job
    // stall_max   : most cycles the HI core waited for the bus in one job
    // excess_max  : max over jobs of (elapsed - stalls): must be the job alone
    // LO core (LO_CORE = 1): iterations reported (total, ended inside HI jobs) and,
    // inside HI jobs, its cycles executing vs waiting for the shared memory
    integer lc_iters = 0, lc_iters_job = 0, lc_run_job = 0, lc_stall_job = 0, lc_bad = 0;
    reg [8*256-1:0] lohex;
    generate if (LO_CORE != 0) begin : g_lohex
        initial if ($value$plusargs("LOHEX=%s", lohex)) $readmemh(lohex, dut.lo[1].g_core.lc.ram);
    end endgenerate
    integer lo_job = 0, lo_this = 0, lo_job_min = 32'h7fffffff, stall_max = 0, excess_max = 0;
    integer lo_wait_max = 0, lw[1:N-1], lo_free_n = 0, quiet_n = 0, run_n = 0;
    // oracle: cycle t is truly quiet if the HI core makes no shared request in
    // t .. t+LAT-1 (judged LAT-1 cycles later from a history of hi_req)
    // unsound: cycles with hi_quiet = 1 in which the HI core nevertheless
    // requests the bus within t .. t+LAT-1 (must stay 0: the lookahead claim)
    integer oracle_n = 0, unsound_n = 0;
    reg [63:0] req_hist = 0, run_hist = 0, quiet_hist = 0;
    reg [31:0] pc_h [0:7]; reg [4:0] dbg_h [0:7];
    // with +AIPCR the claim checked is the lookahead's: AIP's own grants are only predictions
    wire q_chk = dut.aip_cr != 2'd0 ? dut.hi_quiet_la : dut.hi_quiet;
    reg unsound_dbg; initial unsound_dbg = $test$plusargs("UNSDBG");
    reg     run_q2 = 0;
    // +ACCTRACE=<file>: one line "job,cycle,addr" per cycle in which the HI core
    // requests the shared bus inside a job (cycle counted from the job start);
    // with no LO traffic this is the HI core's own access schedule
    integer facc = 0, acc_job = 0, acc_cyc = 0;
    always @(negedge clk) if (!reset) begin
        if (facc) begin
            if (dut.bm_running && !run_q2) begin acc_job = acc_job + 1; acc_cyc = 0; end
            if (dut.bm_running) begin
                if (dut.b_req[0]) $fdisplay(facc, "%0d,%0d,%h", acc_job, acc_cyc, dut.b_addr[31:0]);
                acc_cyc = acc_cyc + 1;
            end
        end
        if (dut.bm_running) begin
            lo_this = lo_this + ((dut.b_gnt & 4'b1110) != 0);
            run_n = run_n + 1;
            req_hist = {req_hist[62:0], dut.b_req[0]};
            run_hist = {run_hist[62:0], 1'b1};
            quiet_hist = {quiet_hist[62:0], q_chk};
            if (run_hist[LAT-1] && (req_hist & ((64'd1 << LAT) - 1)) == 0) oracle_n = oracle_n + 1;
            if (run_hist[LAT-1] && quiet_hist[LAT-1] && (req_hist & ((64'd1 << LAT) - 1)) != 0) begin
                unsound_n = unsound_n + 1;
                if (unsound_dbg && unsound_n <= 6)
                    $display("UNSOUND t=%0d req_hist=%b pc_hist %h %h %h %h %h", $time, req_hist[7:0],
                             pc_h[LAT-1], pc_h[LAT-2], pc_h[1], pc_h[0], dut.la_pc,
                             " vld/pcset/new/rdy/done %b %b %b %b %b", dbg_h[4], dbg_h[3], dbg_h[2], dbg_h[1], dbg_h[0]);
            end
            for (m = 7; m > 0; m = m - 1) begin pc_h[m] = pc_h[m-1]; dbg_h[m] = dbg_h[m-1]; end
            pc_h[0] = dut.la_pc;
`ifdef IBEX_CORE
            dbg_h[0] = {dut.cpu.u_top.u_ibex_core.instr_valid_id, dut.cpu.u_top.u_ibex_core.pc_set,
                        dut.cpu.u_top.u_ibex_core.instr_new_id, dut.cpu.u_top.u_ibex_core.id_in_ready,
                        dut.cpu.u_top.u_ibex_core.instr_id_done};
`endif
            if (q_chk) quiet_n = quiet_n + 1;
            if (dut.bm_lo_free && (dut.b_gnt & 4'b1110) != 0) lo_free_n = lo_free_n + 1;
            for (m = 1; m < N; m = m + 1) begin
                if (dut.b_req[m] && !dut.b_gnt[m]) begin
                    lw[m] = lw[m] + 1;
                    if (lw[m] > lo_wait_max) lo_wait_max = lw[m];
                end else lw[m] = 0;
            end
        end else begin
            for (m = 1; m < N; m = m + 1) lw[m] = 0;
            run_hist = 0; quiet_hist = 0;
        end
        if (dut.lo_rep_valid) begin
            lc_iters = lc_iters + 1;
            if (dut.lo_rep_data[31]) lc_bad = lc_bad + 1;          // LO self-check failed
            if (dut.bm_running) lc_iters_job = lc_iters_job + 1;
        end
        if (dut.bm_running && dut.tg_en[1] && !dut.lo_halted) begin
            if (dut.lo_stalled) lc_stall_job = lc_stall_job + 1; else lc_run_job = lc_run_job + 1;
        end
        if (run_q2 && !dut.bm_running) begin            // a job ended
            lo_job = lo_job + lo_this;
            if (lo_this < lo_job_min) lo_job_min = lo_this;
            if (dut.bmon.stalls > stall_max) stall_max = dut.bmon.stalls;
            if (dut.bmon.elapsed - dut.bmon.stalls > excess_max) excess_max = dut.bmon.elapsed - dut.bmon.stalls;
            lo_this = 0;
        end
        run_q2 = dut.bm_running;
    end

    // ---------------- interrupt latency ----------------
    // cycles from "enabled interrupt pending" to "taken" (taken in the same
    // cycle = 1). Bounded by the longest instruction, since an interrupt
    // waits for the current instruction to finish.
    integer irqs = 0, irq_wait = 0, irq_lat_max = 0;
    always @(negedge clk) if (!reset) begin
        if (dut.cpu.take_irq) begin
            irqs = irqs + 1;
            if (irq_wait + 1 > irq_lat_max) irq_lat_max = irq_wait + 1;
            irq_wait = 0;
        end else if (dut.cpu.irq_pending) irq_wait = irq_wait + 1;
        else irq_wait = 0;
    end

    initial begin
        if (!$value$plusargs("HEX=%s", hexfile)) hexfile = "sw/hi_task.hex";
        if (!$value$plusargs("POLICY=%d", policy)) policy = 0;
        if (!$value$plusargs("PERIOD=%d", period)) period = 100;
        if (!$value$plusargs("BUDGET=%d", budget)) budget = 4;
        if (!$value$plusargs("MODE=%d",   mode))   mode   = 0;
        if (!$value$plusargs("LO=%d",     lo_mask)) lo_mask = 14;
        if (!$value$plusargs("GAP=%d",    gap))    gap    = 0;
        if (!$value$plusargs("MAXCYC=%d", maxcyc64)) maxcyc64 = 2000000;
        if (!$value$plusargs("CLO=%d",    clo))    clo    = 32'h7fffffff;
        if (!$value$plusargs("BMCFG=%d",  bmcfg))  bmcfg  = 0;
        if (!$value$plusargs("LAPRED=%d", lapred)) lapred = 0;   // 1: lookahead2, 2: side table (+STAB=file), 3: side table + interrupts
        if (!$value$plusargs("CREDIT=%d", credit)) credit = 0;
        if (!$value$plusargs("PACE=%d",   pace))   pace   = 0;
        if ($value$plusargs("TRACE=%s", tracefile)) begin
            ftrace = $fopen(tracefile, "w"); $fdisplay(ftrace, "cycle,owner,mode,job");
        end
        if ($value$plusargs("LATLOG=%s", latfile)) begin
            flat = $fopen(latfile, "w"); $fdisplay(flat, "master,latency");
        end
        if ($value$plusargs("COMMIT=%s", pcfile)) fcommit = $fopen(pcfile, "w");
        if ($value$plusargs("ACCTRACE=%s", pcfile)) facc = $fopen(pcfile, "w");
        if ($value$plusargs("PCTRACE=%s", pcfile)) begin
            fpc = $fopen(pcfile, "w"); $fdisplay(fpc, "pc,first,hi_req");
        end
        if ($test$plusargs("VCD")) begin $dumpfile("build/mc_soc.vcd"); $dumpvars(0, tb_mc_soc); end

        init_policy = policy; init_period = period; init_mode = mode;
        init_budget = {N{budget[BW-1:0]}};
        if (!$value$plusargs("DEFER=%d", defer)) defer = 0;
        if ($value$plusargs("HIBUDGET=%d", hibudget)) begin
            init_crit = 4'b0000;                        // HI core regulated too
            init_budget[BW-1:0] = hibudget[BW-1:0];
        end
        tg_en = lo_mask; tg_gap = gap;

        for (m = 0; m < RAM_WORDS; m = m + 1) dut.ram[m] = 32'h00000013;
        $readmemh(hexfile, dut.ram);
        for (m = 0; m < RAM_WORDS; m = m + 1) dut.stab[m] = 34'd0;      // no table: never quiet
        if ($value$plusargs("STAB=%s", stabfile)) $readmemh(stabfile, dut.stab);
        // +AIP=1|2 (rtl/aip.v), +AIPM=margin, +PRED=idle timeout; +AIP=0 +PRED=n: idle timeout only
        if ($value$plusargs("AIP=%d", aipv)) begin
            dut.aip_on = 1'b1; dut.aip_mode = aipv[1:0];
            if ($value$plusargs("AIPM=%d", aipv)) dut.aip_margin = aipv[15:0];
            if ($value$plusargs("PRED=%d", aipv)) dut.aip_timeout = aipv[15:0];
            if ($value$plusargs("AIPCR=%d", aipv)) dut.aip_cr = aipv[1:0];   // 1: AIP while credit is left, 2: and the lookahead
        end
        for (m = 1; m < N; m = m + 1) lw[m] = 0;
        for (m = 0; m < N; m = m + 1) begin
            acc[m] = 0; lat_sum[m] = 0; lat_max[m] = 0; lat_min[m] = 32'h7fffffff; open[m] = 0;
        end

        repeat (3) @(posedge clk); #1 reset = 0;
        if ($test$plusargs("LAOUT")) dut.bmon.outside = 1'b1;      // lookahead outside the jobs too
        while (!halted && cyc64 < maxcyc64) begin @(posedge clk); cyc = cyc + 1; cyc64 = cyc64 + 1; end

        $display("");
        $display("---- %0s after %0d cycles, exit code %0d ----",
                 halted ? "halted" : "TIMEOUT", cyc64, exit_code);
        $display("master        accesses  lat min  lat avg  lat max");
        for (m = 0; m < N; m = m + 1)
            if (acc[m] > 0)
                $display("%0d %-10s %9d %8d %8d %8d", m, m == 0 ? "HI core" : "LO gen",
                         acc[m], lat_min[m], lat_sum[m] / acc[m], lat_max[m]);
            else
                $display("%0d %-10s %9d        -        -        -", m, m == 0 ? "HI core" : "LO gen", 0);
        if (jobs > 0)
            $display("HI job time: min %0d  avg %0d  max %0d cycles over %0d jobs",
                     job_min, job_sum / jobs, job_max, jobs);
        if (ovr > 0)
            $display("budget monitor: %0d overruns, %0d switches to HI mode, overrun->HI mode max %0d cycles, overrun->isolated max %0d cycles, LO grants in HI mode: %0d",
                     ovr, switches, sw_lat_max, iso_lat_max, lo_in_hi);
        if (irqs > 0)
            $display("interrupts: %0d taken, max latency %0d cycles (pending -> taken)", irqs, irq_lat_max);
        if (ftrace) $fclose(ftrace);
        if (fpc)    $fclose(fpc);
        if (facc)   $fclose(facc);
        if (fcommit) $fclose(fcommit);
        if (flat)   $fclose(flat);
        if (LO_CORE != 0)
            $display("LOCORE iters=%0d bad=%0d iters_job=%0d run_job=%0d stall_job=%0d halted=%0d",
                     lc_iters, lc_bad, lc_iters_job, lc_run_job, lc_stall_job, dut.lo_halted);
        $display("RESULT lat=%0d policy=%0d period=%0d budget=%0d mode=%0d lo=%0d gap=%0d halted=%0d exit=%0d cycles=%0d jobs=%0d job_min=%0d job_max=%0d hi_lat_max=%0d lo_acc=%0d job_acc=%0d clo=%0d bmcfg=%0d ovr=%0d switches=%0d sw_lat_max=%0d iso_lat_max=%0d lo_in_hi=%0d irqs=%0d irq_lat_max=%0d masked_max=%0d leak_max=%0d missed=%0d credit=%0d pace=%0d lo_job=%0d lo_job_min=%0d lo_wait_max=%0d stall_max=%0d alone_max=%0d lo_free=%0d quiet_pct=%0d oracle_pct=%0d lapred=%0d unsound=%0d job_acc_in=%0d isr_cyc_max=%0d isr_acc_max=%0d crc=%08h",
                 LAT, policy, period, budget, mode, lo_mask, gap, halted, exit_code, cyc64,
                 jobs, jobs ? job_min : 0, job_max, lat_max[0], acc[1] + acc[2] + acc[3], job_acc,
                 clo, bmcfg, ovr, switches, sw_lat_max, iso_lat_max, lo_in_hi, irqs, irq_lat_max, masked_max, leak_max, missed,
                 credit, pace, lo_job, lo_job_min, lo_wait_max, stall_max, excess_max, lo_free_n, run_n ? $rtoi(100.0 * quiet_n / run_n) : 0, run_n ? $rtoi(100.0 * oracle_n / run_n) : 0, lapred, unsound_n, job_acc_in, isr_cyc_max, isr_acc_max, ~crc_q);
        $finish;
    end
endmodule
