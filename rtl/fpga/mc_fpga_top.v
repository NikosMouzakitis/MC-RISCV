// mc_fpga_top.v -- the MC-RISCV SoC (single-cycle HI core, or Ibex with
// +define+IBEX_CORE) for the FPGA, with
// an APB slave through which a host (the PolarFire SoC's MSS, or a testbench)
// loads a program, configures and starts a run, and reads the measurements.
//
// APB byte address map (paddr[19:0]):
//   0x00000-0x1FFFF  w  local RAM words (program, NOP-filled by the host)
//   0x20000-0x3FFFF  w  side-table entries: bits 31:0; bits 33:32 from ST_HI
//   0x40000-0x5FFFF  w  shared-memory words (the host clears them to 0)
//   0x80000  CTRL     rw bit0 RUN: 0 holds the SoC in reset (memory writes
//                         are accepted only then), 1 starts the run
//   0x80004  STATUS   r  bit0 halted, bit1 timeout, bit2 done, bit3 console
//                         overflow, bit4 report overflow
//   0x80008  MAXCYC_L rw run limit in cycles (low / high word)
//   0x8000C  MAXCYC_H rw
//   0x80010  ST_HI    rw side-table bits 33:32 for the next entry write
//   0x80014  EXIT     r  exit code
//   0x80020  POLICY   0x80024 PERIOD   0x80028 BUDGET  0x8002C MODE
//   0x80030  DEFER    0x80034 CLO      0x80038 BMCFG   0x8003C LAPRED
//            (BMCFG bit 4: lookahead enforced outside the jobs too, budget_monitor.v OUTSIDE)
//   0x80040  CREDIT   0x80044 PACE     0x80048 LO      0x8004C GAP
//   0x80050  HIBUDGET (bit 31: regulate the HI core with budget bits 15:0)
//   0x80100+4k        r  counters, in the order of the list below (k = 28:
//                         CRC-32 of the retired-instruction stream)
//   0x80200  CONSOLE  r  bit8 valid, bits 7:0 the oldest character (popped)
//   0x80204  REPORT   r  oldest report value (popped); REP_N says how many
//   0x80208  REP_N    r
// The configuration registers have the defaults of tb_mc_soc.v.
module mc_fpga_top #(
    parameter LAT       = 4,
    parameter RAM_WORDS = 32768,
    parameter CON_AW    = 12,       // console FIFO: 4096 characters
    parameter REP_AW    = 6         // report FIFO: 64 values
)(
    input             clk,
    input             presetn,
    input             psel,
    input             penable,
    input             pwrite,
    input      [19:0] paddr,
    input      [31:0] pwdata,
    output reg [31:0] prdata,
    output            pready,
    output            pslverr,
    output            led_run,
    output            led_done
);
    localparam N = 4, BW = 16, PW = 16;
    assign pready = 1'b1;
    assign pslverr = 1'b0;

    wire wr = psel & penable & pwrite;
    wire rd = psel & penable & ~pwrite;

    // ---------------- control and configuration ----------------
    reg        run;
    reg [63:0] maxcyc;
    reg [1:0]  st_hi;
    reg [31:0] c_policy, c_period, c_budget, c_mode, c_defer, c_clo, c_bmcfg, c_lapred;
    reg [31:0] c_credit, c_pace, c_lo, c_gap, c_hibudget;
    wire       soc_reset = ~presetn | ~run;

    always @(posedge clk) begin
        if (!presetn) begin
            run <= 0; maxcyc <= 64'd2000000; st_hi <= 0;
            c_policy <= 0; c_period <= 100; c_budget <= 4; c_mode <= 0; c_defer <= 0;
            c_clo <= 32'h7fffffff; c_bmcfg <= 0; c_lapred <= 0; c_credit <= 0; c_pace <= 0;
            c_lo <= 14; c_gap <= 0; c_hibudget <= 0;
        // paddr[9] is not decoded: the host must not write to the read-only words from 0x80200 on (mc_host.c does not)
        end else if (wr && paddr[19] && paddr[8] == 1'b0) begin
            case (paddr[7:0])
                8'h00: run <= pwdata[0];
                8'h08: maxcyc[31:0]  <= pwdata;
                8'h0C: maxcyc[63:32] <= pwdata;
                8'h10: st_hi <= pwdata[1:0];
                8'h20: c_policy <= pwdata;  8'h24: c_period <= pwdata;
                8'h28: c_budget <= pwdata;  8'h2C: c_mode   <= pwdata;
                8'h30: c_defer  <= pwdata;  8'h34: c_clo    <= pwdata;
                8'h38: c_bmcfg  <= pwdata;  8'h3C: c_lapred <= pwdata;
                8'h40: c_credit <= pwdata;  8'h44: c_pace   <= pwdata;
                8'h48: c_lo     <= pwdata;  8'h4C: c_gap    <= pwdata;
                8'h50: c_hibudget <= pwdata;
                default: ;
            endcase
        end
    end

    // memory loader: only while the SoC is held in reset
    wire        ld    = wr & soc_reset & ~paddr[19];
    wire        ld_ram = ld & (paddr[18:17] == 2'b00);
    wire        ld_st  = ld & (paddr[18:17] == 2'b01);
    wire        ld_sh  = ld & (paddr[18:17] == 2'b10);
    wire [31:0] ld_widx = {17'd0, paddr[16:2]};

    // ---------------- the SoC ----------------
    wire        halted, io_valid, rep_valid;
    wire [7:0]  io_char;
    wire [31:0] rep_data, exit_code;
    wire [N-1:0] o_req, o_gnt, o_ack;
    wire        o_running, o_quiet, o_take_irq, o_irq_pending, o_mret, o_overrun, o_mode, o_lo_free;
    wire        o_isr_take, o_isr_end;
    wire [31:0] o_stalls, o_elapsed, o_pc, o_instr, o_wval;
    wire        o_retire;
    wire [4:0]  o_rd;
    wire        hireg = c_hibudget[31];
    wire [N*BW-1:0] init_budget = hireg ? {{(N-1){c_budget[BW-1:0]}}, c_hibudget[BW-1:0]}
                                        : {N{c_budget[BW-1:0]}};

    mc_soc #(.N(N), .LAT(LAT), .RAM_WORDS(RAM_WORDS), .BW(BW), .PW(PW), .LOOK(LAT)) soc(
        .clk(clk), .reset(soc_reset),
        .init_policy(c_policy[1:0]), .init_crit(hireg ? 4'b0000 : 4'b0001), .init_period(c_period[PW-1:0]),
        .init_budget(init_budget), .init_mode(c_mode[0]), .init_defer(c_defer[0]),
        .init_bm_budget(c_clo), .init_la_pred(c_lapred[1:0]), .init_bm_cfg(c_bmcfg[3:0]),
        .init_bm_credit(c_credit), .init_bm_pace(c_pace), .init_bm_outside(c_bmcfg[4]),
        .tg_en(c_lo[N-1:0]), .tg_gap(c_gap[15:0]),
        .halted(halted), .io_valid(io_valid), .io_char(io_char),
        .rep_valid(rep_valid), .rep_data(rep_data), .exit_code(exit_code),
        .ld_ram_we(ld_ram), .ld_st_we(ld_st), .ld_sh_we(ld_sh), .ld_widx(ld_widx),
        .ld_wdata(pwdata), .ld_wdata_hi(st_hi),
        .obs_b_req(o_req), .obs_b_gnt(o_gnt), .obs_b_ack(o_ack), .obs_running(o_running),
        .obs_hi_quiet(o_quiet), .obs_take_irq(o_take_irq), .obs_irq_pending(o_irq_pending),
        .obs_mret(o_mret), .obs_isr_take(o_isr_take), .obs_isr_end(o_isr_end), .obs_overrun(o_overrun), .obs_mode(o_mode), .obs_lo_free(o_lo_free),
        .obs_stalls(o_stalls), .obs_elapsed(o_elapsed),
        .obs_retire(o_retire), .obs_pc(o_pc), .obs_instr(o_instr), .obs_rd(o_rd), .obs_wval(o_wval)
    );

    // ---------------- measurement ----------------
    // The testbench stops one cycle after the SoC halts and counts that cycle
    // too; the SoC itself keeps running afterwards, but the counters, FIFOs
    // and the exit code freeze.
    wire [63:0] cycles;
    reg         halted_q;
    always @(posedge clk) halted_q <= soc_reset ? 1'b0 : halted;
    wire        timeout = cycles >= maxcyc;
    wire        done    = halted_q | timeout;
    wire        en      = ~soc_reset & ~done;
    reg  [31:0] exit_q;
    always @(posedge clk) if (soc_reset) exit_q <= 0; else if (en) exit_q <= exit_code;
    wire [31:0] jobs, job_min, job_max, job_sum, acc0, lo_acc, acc_in, job_acc, job_acc_in, hi_lat_max;
    wire [31:0] lo_job, lo_job_min, lo_wait_max, stall_max, excess_max, lo_free_n, quiet_n, run_n;
    wire [31:0] oracle_n, unsound_n, irqs, irq_lat_max, isr_cyc_max, isr_acc_max, ovr, switches, crc;

`ifdef IBEX_CORE
    localparam IBEX = 1;
`else
    localparam IBEX = 0;
`endif
    mc_meas #(.N(N), .LAT(LAT), .IBEX(IBEX)) meas(
        .clk(clk), .clr(soc_reset), .en(en),
        .b_req(o_req), .b_gnt(o_gnt), .b_ack(o_ack), .running(o_running), .hi_quiet(o_quiet),
        .lo_free(o_lo_free), .take_irq(o_take_irq), .irq_pending(o_irq_pending), .mret(o_mret),
        .isr_take(o_isr_take), .isr_end(o_isr_end),
        .overrun(o_overrun), .mode(o_mode), .stalls(o_stalls), .elapsed(o_elapsed),
        .rep_valid(rep_valid), .rep_data(rep_data),
        .retire(o_retire), .pc(o_pc), .instr(o_instr), .rd(o_rd), .wval(o_wval),
        .cycles(cycles), .jobs(jobs), .job_min(job_min), .job_max(job_max), .job_sum(job_sum),
        .acc0(acc0), .lo_acc(lo_acc), .acc_in(acc_in), .job_acc(job_acc), .job_acc_in(job_acc_in),
        .hi_lat_max(hi_lat_max), .lo_job(lo_job), .lo_job_min(lo_job_min), .lo_wait_max(lo_wait_max),
        .stall_max(stall_max), .excess_max(excess_max), .lo_free_n(lo_free_n), .quiet_n(quiet_n),
        .run_n(run_n), .oracle_n(oracle_n), .unsound_n(unsound_n), .irqs(irqs), .irq_lat_max(irq_lat_max),
        .isr_cyc_max(isr_cyc_max), .isr_acc_max(isr_acc_max), .ovr(ovr), .switches(switches), .crc(crc)
    );

    // counter list (APB 0x80100 + 4k), as in the RESULT line of the testbench
    reg [31:0] cnt_mux;
    always @(*) begin
        case (paddr[7:2])
            6'd0:  cnt_mux = cycles[31:0];   6'd1:  cnt_mux = cycles[63:32];
            6'd2:  cnt_mux = jobs;           6'd3:  cnt_mux = job_min;
            6'd4:  cnt_mux = job_max;        6'd5:  cnt_mux = job_sum;
            6'd6:  cnt_mux = acc0;           6'd7:  cnt_mux = lo_acc;
            6'd8:  cnt_mux = acc_in;         6'd9:  cnt_mux = job_acc;
            6'd10: cnt_mux = job_acc_in;     6'd11: cnt_mux = hi_lat_max;
            6'd12: cnt_mux = lo_job;         6'd13: cnt_mux = lo_job_min;
            6'd14: cnt_mux = lo_wait_max;    6'd15: cnt_mux = stall_max;
            6'd16: cnt_mux = excess_max;     6'd17: cnt_mux = lo_free_n;
            6'd18: cnt_mux = quiet_n;        6'd19: cnt_mux = run_n;
            6'd20: cnt_mux = oracle_n;       6'd21: cnt_mux = unsound_n;
            6'd22: cnt_mux = irqs;           6'd23: cnt_mux = irq_lat_max;
            6'd24: cnt_mux = isr_cyc_max;    6'd25: cnt_mux = isr_acc_max;
            6'd26: cnt_mux = ovr;            6'd27: cnt_mux = switches;
            6'd28: cnt_mux = crc;
            default: cnt_mux = 32'hDEAD_BEEF;
        endcase
    end

    // ---------------- console and report FIFOs ----------------
    reg [7:0]  con [0:(1<<CON_AW)-1];
    reg [CON_AW:0] con_w, con_r;
    reg        con_ovf;
    reg [31:0] rep [0:(1<<REP_AW)-1];
    reg [REP_AW:0] rep_w, rep_r;
    reg        rep_ovf;
    wire       con_empty = con_w == con_r;
    wire       con_full  = (con_w - con_r) == (1 << CON_AW);
    wire       rep_empty = rep_w == rep_r;
    wire       rep_full  = (rep_w - rep_r) == (1 << REP_AW);
    wire       pop_con = rd && paddr == 20'h80200 && !con_empty;
    wire       pop_rep = rd && paddr == 20'h80204 && !rep_empty;
    wire       io_in   = io_valid & en;
    wire       rep_in  = rep_valid & en;

    always @(posedge clk) begin
        if (soc_reset) begin
            con_w <= 0; con_r <= 0; con_ovf <= 0; rep_w <= 0; rep_r <= 0; rep_ovf <= 0;
        end else begin
            if (io_in) begin
                if (!con_full) begin con[con_w[CON_AW-1:0]] <= io_char; con_w <= con_w + 1; end
                else con_ovf <= 1;
            end
            if (pop_con) con_r <= con_r + 1;
            if (rep_in) begin
                if (!rep_full) begin rep[rep_w[REP_AW-1:0]] <= rep_data; rep_w <= rep_w + 1; end
                else rep_ovf <= 1;
            end
            if (pop_rep) rep_r <= rep_r + 1;
        end
    end

    // ---------------- APB read ----------------
    always @(*) begin
        prdata = 32'd0;
        if (paddr[19]) begin
            if (paddr[8]) prdata = cnt_mux;
            else if (paddr[9]) begin
                case (paddr[7:0])
                    8'h00: prdata = con_empty ? 32'd0 : {23'd0, 1'b1, con[con_r[CON_AW-1:0]]};
                    8'h04: prdata = rep_empty ? 32'd0 : rep[rep_r[REP_AW-1:0]];
                    8'h08: prdata = {{(31-REP_AW){1'b0}}, rep_w - rep_r};
                    default: ;
                endcase
            end else begin
                case (paddr[7:0])
                    8'h00: prdata = {31'd0, run};
                    8'h04: prdata = {27'd0, rep_ovf, con_ovf, done, timeout, halted_q};
                    8'h08: prdata = maxcyc[31:0];   8'h0C: prdata = maxcyc[63:32];
                    8'h10: prdata = {30'd0, st_hi}; 8'h14: prdata = exit_q;
                    8'h20: prdata = c_policy;  8'h24: prdata = c_period;
                    8'h28: prdata = c_budget;  8'h2C: prdata = c_mode;
                    8'h30: prdata = c_defer;   8'h34: prdata = c_clo;
                    8'h38: prdata = c_bmcfg;   8'h3C: prdata = c_lapred;
                    8'h40: prdata = c_credit;  8'h44: prdata = c_pace;
                    8'h48: prdata = c_lo;      8'h4C: prdata = c_gap;
                    8'h50: prdata = c_hibudget;
                    default: ;
                endcase
            end
        end
    end

    assign led_run  = run & ~done;
    assign led_done = run & done;
endmodule
