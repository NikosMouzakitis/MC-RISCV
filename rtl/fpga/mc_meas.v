// mc_meas.v -- hardware copy of the measurements of tb/tb_mc_soc.v, for the
// FPGA build: the same counters, with the same definitions, so that a run on
// the board can be compared number by number with a Verilator run.
//
// The testbench samples the SoC at the negative clock edge, where every
// signal of the cycle has settled; this unit samples the same values at the
// next positive edge (en = the SoC runs: out of reset and not yet halted or
// timed out). Where the testbench uses a counter right after updating it in
// the same cycle (job_acc at a report), the next value is used here.
module mc_meas #(
    parameter N   = 4,
    parameter LAT = 4,
    parameter IBEX = 0      // handler time as tb_mc_soc.v measures it on Ibex
)(
    input             clk,
    input             clr,          // SoC held in reset: clear everything
    input             en,
    input  [N-1:0]    b_req,
    input  [N-1:0]    b_gnt,
    input  [N-1:0]    b_ack,
    input             running,      // budget monitor: a HI job runs
    input             hi_quiet,
    input             lo_free,
    input             take_irq,
    input             irq_pending,
    input             mret,
    input             isr_take,     // Ibex: handler time starts (IRQ_TAKEN)
    input             isr_end,      // Ibex: ... and ends at the first instruction in ID/EX after mret
    input             overrun,
    input             mode,
    input      [31:0] stalls,
    input      [31:0] elapsed,
    input             rep_valid,
    input      [31:0] rep_data,
    input             retire,       // an instruction retires (the tb's +COMMIT line)
    input      [31:0] pc,
    input      [31:0] instr,
    input      [4:0]  rd,           // destination register, 0 if none
    input      [31:0] wval,
    output reg [63:0] cycles,
    output reg [31:0] jobs, job_min, job_max, job_sum,
    output reg [31:0] acc0, lo_acc, acc_in, job_acc, job_acc_in, hi_lat_max,
    output reg [31:0] lo_job, lo_job_min, lo_wait_max, stall_max, excess_max,
    output reg [31:0] lo_free_n, quiet_n, run_n, oracle_n, unsound_n,
    output reg [31:0] irqs, irq_lat_max, isr_cyc_max, isr_acc_max,
    output reg [31:0] ovr, switches,
    output     [31:0] crc           // CRC-32 of the retired-instruction stream
);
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

    // execution signature: CRC over (pc, instr, rd, value if rd != 0) of every
    // retired instruction, one record per cycle, one cycle behind
    reg        rec_v;
    reg [31:0] rec_pc, rec_ins, rec_val, crc_q;
    reg [4:0]  rec_rd;
    assign crc = ~crc_q;
    always @(posedge clk) begin
        if (clr) begin
            rec_v <= 0; crc_q <= 32'hFFFFFFFF;
        end else begin
            rec_v <= en & retire;
            rec_pc <= pc; rec_ins <= instr; rec_rd <= rd; rec_val <= wval;
            if (rec_v) crc_q <= crc32_rec(crc_q, rec_pc, rec_ins, rec_rd, rec_val);
        end
    end

    integer m;
    // ---- per-master access tracking (tb: bus monitor) ----
    reg  [N-1:0]  open;
    reg  [63:0]   start [0:N-1];
    wire [N-1:0]  close = open & b_ack;
    wire [N-1:0]  open_n = (open & ~b_ack) | (~(open & ~b_ack) & b_req);
    wire          lo_close = |close[N-1:1];
    wire [31:0]   acc0_n   = acc0 + close[0];
    wire [31:0]   acc_in_n = acc_in + (close[0] & running);
    wire [63:0]   hi_lat   = cycles - start[0] + 1;

    // ---- report bookkeeping ----
    reg  [31:0] acc_at_rep, acc_in_at_rep;

    // ---- inside jobs (tb: interference credit block) ----
    reg  [31:0] lo_this;
    reg  [63:0] req_hist, run_hist, quiet_hist;
    wire [63:0] req_h_n   = {req_hist[62:0], b_req[0]};
    wire [63:0] run_h_n   = {run_hist[62:0], 1'b1};
    wire [63:0] quiet_h_n = {quiet_hist[62:0], hi_quiet};
    wire [63:0] lmask     = (64'd1 << LAT) - 1;
    wire        lo_g      = |b_gnt[N-1:1];
    reg  [31:0] lw [1:N-1];
    reg         run_q2;

    // ---- interrupts ----
    reg  [31:0] irq_wait;
    reg  [63:0] isr_t0;
    reg         isr_open, isr_mret;
    reg  [31:0] isr_acc0;
    reg         mode_q;

    always @(posedge clk) begin
        if (clr) begin
            cycles <= 0; jobs <= 0; job_min <= 32'h7fffffff; job_max <= 0; job_sum <= 0;
            acc0 <= 0; lo_acc <= 0; acc_in <= 0; job_acc <= 0; job_acc_in <= 0; hi_lat_max <= 0;
            lo_job <= 0; lo_job_min <= 32'h7fffffff; lo_wait_max <= 0; stall_max <= 0; excess_max <= 0;
            lo_free_n <= 0; quiet_n <= 0; run_n <= 0; oracle_n <= 0; unsound_n <= 0;
            irqs <= 0; irq_lat_max <= 0; isr_cyc_max <= 0; isr_acc_max <= 0; ovr <= 0; switches <= 0;
            open <= 0; acc_at_rep <= 0; acc_in_at_rep <= 0; lo_this <= 0;
            req_hist <= 0; run_hist <= 0; quiet_hist <= 0; run_q2 <= 0;
            irq_wait <= 0; isr_t0 <= 0; isr_open <= 0; isr_mret <= 0; isr_acc0 <= 0; mode_q <= 0;
            for (m = 0; m < N; m = m + 1) start[m] <= 0;
            for (m = 1; m < N; m = m + 1) lw[m] <= 0;
        end else if (en) begin
            cycles <= cycles + 1;
            // bus monitor
            acc0 <= acc0_n; acc_in <= acc_in_n;
            lo_acc <= lo_acc + close[1] + close[2] + close[3];
            if (close[0] && hi_lat[31:0] > hi_lat_max) hi_lat_max <= hi_lat[31:0];
            for (m = 0; m < N; m = m + 1)
                if (!(open[m] & ~b_ack[m]) && b_req[m]) start[m] <= cycles;
            open <= open_n;
            // job reports (the program writes its job time to the report register)
            if (rep_valid) begin
                job_acc <= acc0_n - acc_at_rep;       acc_at_rep <= acc0_n;
                job_acc_in <= acc_in_n - acc_in_at_rep; acc_in_at_rep <= acc_in_n;
                jobs <= jobs + 1; job_sum <= job_sum + rep_data;
                if (rep_data > job_max) job_max <= rep_data;
                if (rep_data < job_min) job_min <= rep_data;
            end
            // inside HI jobs
            if (running) begin
                lo_this <= lo_this + lo_g;
                run_n <= run_n + 1;
                req_hist <= req_h_n; run_hist <= run_h_n; quiet_hist <= quiet_h_n;
                if (run_h_n[LAT-1] && (req_h_n & lmask) == 0) oracle_n <= oracle_n + 1;
                if (run_h_n[LAT-1] && quiet_h_n[LAT-1] && (req_h_n & lmask) != 0) unsound_n <= unsound_n + 1;
                if (hi_quiet) quiet_n <= quiet_n + 1;
                if (lo_free && lo_g) lo_free_n <= lo_free_n + 1;
                for (m = 1; m < N; m = m + 1)
                    if (b_req[m] && !b_gnt[m]) begin
                        lw[m] <= lw[m] + 1;
                        if (lw[m] + 1 > lo_wait_max) lo_wait_max <= lw[m] + 1;
                    end else lw[m] <= 0;
            end else begin
                for (m = 1; m < N; m = m + 1) lw[m] <= 0;
                run_hist <= 0; quiet_hist <= 0;
            end
            if (run_q2 && !running) begin            // a job ended
                lo_job <= lo_job + lo_this;
                if (lo_this < lo_job_min) lo_job_min <= lo_this;
                if (stalls > stall_max) stall_max <= stalls;
                if (elapsed - stalls > excess_max) excess_max <= elapsed - stalls;
                lo_this <= 0;
            end
            run_q2 <= running;
            // interrupt latency
            if (take_irq) begin
                irqs <= irqs + 1;
                if (irq_wait + 1 > irq_lat_max) irq_lat_max <= irq_wait + 1;
                irq_wait <= 0;
            end else if (irq_pending) irq_wait <= irq_wait + 1;
            else irq_wait <= 0;
            // interrupt handlers inside HI jobs: take -> mret, inclusive
            if (running && IBEX) begin
                // from the cycle the controller decides to take the interrupt to
                // the cycle before the interrupted code's next instruction enters
                // ID/EX after the handler's mret
                if (!isr_open && isr_take) begin
                    isr_open <= 1; isr_t0 <= cycles; isr_acc0 <= acc0_n; isr_mret <= 0;
                end else if (isr_open && !isr_mret && mret)
                    isr_mret <= 1;
                else if (isr_open && isr_mret && isr_end) begin
                    if (cycles - isr_t0 > {32'd0, isr_cyc_max}) isr_cyc_max <= cycles[31:0] - isr_t0[31:0];
                    if (acc0_n - isr_acc0 > isr_acc_max) isr_acc_max <= acc0_n - isr_acc0;
                    isr_open <= 0; isr_mret <= 0;
                end
            end else if (running) begin
                if (!isr_open && take_irq) begin
                    isr_open <= 1; isr_t0 <= cycles; isr_acc0 <= acc0_n;
                end else if (isr_open && mret) begin
                    if (cycles - isr_t0 + 1 > {32'd0, isr_cyc_max}) isr_cyc_max <= cycles[31:0] - isr_t0[31:0] + 1;
                    if (acc0_n - isr_acc0 > isr_acc_max) isr_acc_max <= acc0_n - isr_acc0;
                    isr_open <= 0;
                end
            end
            // budget monitor
            if (overrun) ovr <= ovr + 1;
            if (mode && !mode_q) switches <= switches + 1;
            mode_q <= mode;
        end
    end
endmodule
