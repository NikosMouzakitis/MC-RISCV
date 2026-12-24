// tb_arbiter.v — unit test of mc_arbiter + shared_mem with random traffic.
//
// 4 random masters (master 0 = HI, 1..3 = LO) run against the arbiter in four
// phases: RR, FP, MC in LO mode, MC in HI mode. Every cycle the testbench
// checks the rules below; any violation is printed and counted.
//
//   R1 at most one grant per cycle
//   R2 a grant only goes to a master that requests
//   R3 a grant only when the bus is free (no overlap of transactions)
//   R4 work-conserving: a requesting HI master is never left waiting on a free bus
//   R5 FP : no LO grant while a HI master requests
//   R6 MC/HI mode : no LO grant at all
//   R7 MC/LO mode : LO master i gets <= budget[i] grants per period
//   R8 RR : while master i waits, the others get at most N-1 grants
//   R9 an ack only reaches a master with a transaction in flight
//   R10 data: each master writes its own word and reads it back intact
//   R12 burst phases (LO masters raise lock, bursts of 1..8 beats): while a
//       burst is reserved and its master presents the next beat, no other
//       master is granted, and the beat is granted as soon as the bus is free
//   R13 FP with bursts: a HI request waits at most one burst + one transfer
//   (R4-R8 are not checked in a reserved cycle: there the burst goes first)
`timescale 1ns/1ps
module tb_arbiter;
    localparam N = 4, BW = 16, PW = 16, LAT = 3;
    localparam PERIOD = 40;

    reg clk = 0, reset = 1;
    always #5 clk = ~clk;

    // ---------------- DUT ----------------
    reg  [N-1:0]    req, we;
    reg  [N*32-1:0] addr, wdata;
    wire [N*4-1:0]  be = {N{4'hF}};
    wire [N-1:0]    gnt, ack;
    wire [31:0]     rdata;
    wire m_req, m_we, m_ack; wire [31:0] m_addr, m_wdata, m_rdata; wire [3:0] m_be;

    reg  [1:0]      policy;
    reg  [N-1:0]    crit = 4'b0001;
    reg  [PW-1:0]   period;
    wire [N*BW-1:0] budget = {16'd3, 16'd1, 16'd2, 16'd0};   // master3..0
    reg             mode_set = 0, mode_clr = 0, defer = 0;
    reg  [N-1:0]    lockr = 0;      // lock of each master's current request
    reg             bursts = 0;     // burst phases: LO masters issue bursts
    integer         left [0:N-1];   // beats left in the current burst
    wire            mode, tick;

    mc_arbiter #(.N(N), .BW(BW), .PW(PW)) dut(
        .clk(clk), .reset(reset),
        .req(req_eff), .addr(addr), .we(we), .wdata(wdata), .be(be),
        .gnt(gnt), .ack(ack), .rdata(rdata),
        .m_req(m_req), .m_addr(m_addr), .m_we(m_we), .m_wdata(m_wdata), .m_be(m_be),
        .m_ack(m_ack), .m_rdata(m_rdata),
        .cfg_policy(policy), .cfg_crit(crit), .cfg_period(period), .cfg_budget(budget),
        .cfg_defer(defer), .lo_block(1'b0), .lo_free(1'b0), .la_mode(1'b0), .mode_set(mode_set), .lock(lock_eff), .mode_clr(mode_clr),
        .mode(mode), .period_tick(tick), .budget_left()
    );
    shared_mem #(.WORDS(64), .LAT(LAT)) mem(
        .clk(clk), .reset(reset), .req(m_req), .addr(m_addr), .we(m_we),
        .wdata(m_wdata), .be(m_be), .ack(m_ack), .rdata(m_rdata));

    // ---------------- random masters ----------------
    // state per master: 0 idle, 1 requesting, 2 waiting for ack
    integer st[0:N-1], prob[0:N-1];
    reg [31:0] last_w [0:N-1];      // last value written by master i
    reg        is_rd  [0:N-1];      // the in-flight transaction is a read
    integer i, j, errors = 0;
    // burst phases: the next beat is presented in the ack cycle of the previous
    // one (as traffic_gen does), else the reservation would end
    wire [N-1:0] chain, req_eff, lock_eff;
    genvar gm;
    generate for (gm = 0; gm < N; gm = gm + 1) begin : g_chain
        assign chain[gm]    = bursts && st[gm] == 2 && ack[gm] && left[gm] > 0;
        assign req_eff[gm]  = req[gm] | chain[gm];
        assign lock_eff[gm] = chain[gm] ? (left[gm] > 1) : lockr[gm];
    end endgenerate

    // Masters update with nonblocking assignments at the clock edge, like
    // real flops, so they never race with the arbiter sampling gnt.
    task automatic new_request(input integer m);
        begin
            st[m] <= 1; req[m] <= 1;
            we[m] <= $random & 1;
            addr[m*32 +: 32]  <= m * 4;               // own word
            wdata[m*32 +: 32] <= $random;
            if (bursts && m != 0) begin
                if (left[m] == 0) left[m] = 1 + ($unsigned($random) % 8);
                lockr[m] <= (left[m] > 1);
                left[m] = left[m] - 1;
            end else lockr[m] <= 1'b0;
        end
    endtask

    always @(posedge clk) if (!reset) begin
        for (i = 0; i < N; i = i + 1) begin
            case (st[i])
                0: if (($random & 255) < prob[i]) new_request(i);
                1: if (gnt[i]) begin
                       st[i] <= 2; req[i] <= 0; is_rd[i] <= !we[i];
                       if (we[i]) last_w[i] <= wdata[i*32 +: 32];
                   end
                2: if (ack[i]) begin
                       if (is_rd[i] && rdata !== last_w[i]) begin
                           errors = errors + 1;
                           $display("R10 FAIL t=%0t m%0d read %h expected %h", $time, i, rdata, last_w[i]);
                       end
                       if (chain[i]) begin                     // next beat of the burst
                           lockr[i] <= (left[i] > 1);
                           left[i] = left[i] - 1;
                           if (gnt[i]) st[i] <= 2;                 // granted in the ack cycle
                           else begin st[i] <= 1; req[i] <= 1; end
                       end else begin
                           st[i] <= 0;
                           if (($random & 255) < prob[i]) new_request(i);  // back-to-back
                       end
                   end
            endcase
        end
    end

    // ---------------- rule checks (mid-cycle, signals settled) ----------------
    integer lo_in_period [0:N-1];
    integer others_while_wait [0:N-1];
    integer grants [0:N-1], maxwait [0:N-1], waitc [0:N-1];
    integer phase_errors, pend_cycles = 0, defer_waits = 0, k;

    function integer budget_of(input integer m); budget_of = budget[m*BW +: BW]; endfunction

    // model of the burst reservation
    reg rsv_v = 0; integer rsv_m = 0, gsel;
    wire bus_free = !dut.busy || m_ack;
    wire rcyc = rsv_v && req_eff[rsv_m];   // this cycle belongs to a reserved burst
    // the model's state changes at the clock edge (it reads the cycle's values)
    integer gm2;
    always @(posedge clk) if (!reset) begin
        gsel = -1;
        for (gm2 = 0; gm2 < N; gm2 = gm2 + 1) if (gnt[gm2]) gsel = gm2;
        if (gsel >= 0) begin rsv_v <= lock_eff[gsel]; rsv_m <= gsel; end
        else if (bus_free && !rcyc) rsv_v <= 0;
    end
    always @(negedge clk) if (!reset) begin
        // R12
        if (rcyc && gnt != 0 && !gnt[rsv_m]) begin errors=errors+1; $display("R12 FAIL t=%0t gnt=%b reserved m%0d", $time, gnt, rsv_m); end
        if (rcyc && bus_free && !gnt[rsv_m]) begin errors=errors+1; $display("R12 FAIL t=%0t burst beat of m%0d not granted", $time, rsv_m); end
        // R7 bookkeeping: a period may start in a reserved cycle (the checks skip it)
        if (rcyc && policy[1] && period != 0 && tick) for (j = 0; j < N; j = j + 1) lo_in_period[j] = 0;
    end

    always @(negedge clk) if (!reset && !rcyc) begin
        // R1
        if ((gnt & (gnt - 1)) != 0) begin errors=errors+1; $display("R1 FAIL t=%0t gnt=%b", $time, gnt); end
        // R2
        if ((gnt & ~req_eff) != 0)  begin errors=errors+1; $display("R2 FAIL t=%0t gnt=%b req=%b", $time, gnt, req_eff); end
        // R3
        if (gnt != 0 && dut.busy && !m_ack) begin errors=errors+1; $display("R3 FAIL t=%0t", $time); end
        // R4
        if ((!dut.busy || m_ack) && (req_eff & crit) != 0 && gnt == 0) begin
            errors=errors+1; $display("R4 FAIL t=%0t req=%b", $time, req_eff);
        end
        // R5
        if (policy[0] && (req_eff & crit) != 0 && (gnt & ~crit) != 0) begin
            errors=errors+1; $display("R5 FAIL t=%0t", $time);
        end
        // R6
        if (policy[1] && mode && (gnt & ~crit) != 0) begin
            errors=errors+1; $display("R6 FAIL t=%0t gnt=%b", $time, gnt);
        end
        // R7
        if (policy[1] && period != 0) begin
            for (j = 0; j < N; j = j + 1) begin
                if (tick) lo_in_period[j] = 0;
                if (gnt[j] && !crit[j]) begin
                    lo_in_period[j] = lo_in_period[j] + 1;
                    if (lo_in_period[j] > budget_of(j)) begin
                        errors=errors+1; $display("R7 FAIL t=%0t m%0d %0d grants > budget %0d",
                                                  $time, j, lo_in_period[j], budget_of(j));
                    end
                end
            end
        end
        // R8 + statistics
        for (j = 0; j < N; j = j + 1) begin
            if (gnt[j]) begin
                grants[j] = grants[j] + 1;
                if (waitc[j] > maxwait[j]) maxwait[j] = waitc[j];
                waitc[j] = 0; others_while_wait[j] = 0;
            end else if (req_eff[j]) begin
                waitc[j] = waitc[j] + 1;
                if (gnt != 0) begin
                    others_while_wait[j] = others_while_wait[j] + 1;
                    if (policy == 0 && others_while_wait[j] > N - 1) begin
                        errors=errors+1; $display("R8 FAIL t=%0t m%0d passed over %0d times", $time, j, others_while_wait[j]);
                    end
                end
            end
        end
        // R11 (deferred mode): no LO grant on the tick that ends the wait, and the
        //     wait for HI mode never exceeds one regulation period
        if (dut.mode_pend) begin
            pend_cycles = pend_cycles + 1;
            if (tick && (gnt & ~crit) != 0) begin errors=errors+1; $display("R11 FAIL t=%0t LO grant on the switch tick", $time); end
            if (pend_cycles > period) begin errors=errors+1; $display("R11 FAIL t=%0t deferred %0d > period", $time, pend_cycles); end
        end else pend_cycles = 0;
        // R9
        for (j = 0; j < N; j = j + 1)
            if (ack[j] && st[j] != 2) begin errors=errors+1; $display("R9 FAIL t=%0t m%0d", $time, j); end
    end

    // ---------------- phases ----------------
    task automatic run_phase(input [8*24-1:0] name, input [1:0] pol, input [PW-1:0] per,
                             input integer hi_mode, input integer cycles);
        begin
            for (j = 0; j < N; j = j + 1) left[j] = 0;
            policy = pol; period = per;
            @(negedge clk); mode_set = hi_mode; mode_clr = !hi_mode;
            @(negedge clk); mode_set = 0; mode_clr = 0;
            for (j = 0; j < N; j = j + 1) begin
                grants[j] = 0; maxwait[j] = 0; waitc[j] = 0; lo_in_period[j] = 0;
                others_while_wait[j] = 0;
            end
            phase_errors = errors;
            repeat (cycles) @(posedge clk);
            if (name != 0) $display("%0s errors=%0d | grants m0(HI)=%0d m1=%0d m2=%0d m3=%0d | max wait m0=%0d m1=%0d m2=%0d m3=%0d",
                     name, errors - phase_errors, grants[0], grants[1], grants[2], grants[3],
                     maxwait[0], maxwait[1], maxwait[2], maxwait[3]);
        end
    endtask

    initial begin
        if ($test$plusargs("vcd")) begin $dumpfile("build/tb_arbiter.vcd"); $dumpvars(0, tb_arbiter); end
        req = 0; we = 0; addr = 0; wdata = 0; policy = 0; period = 0;
        for (i = 0; i < N; i = i + 1) begin st[i] = 0; last_w[i] = 0; end
        // master 0 (HI) requests often, LO masters are memory hogs
        prob[0] = 200; prob[1] = 256; prob[2] = 256; prob[3] = 256;
        // initialise memory words so reads before the first write are defined
        for (i = 0; i < 64; i = i + 1) mem.mem[i] = 0;

        repeat (3) @(posedge clk); reset = 0;
        $display("LAT=%0d  budgets m1=2 m2=1 m3=3 per %0d cycles  (max wait in cycles)", LAT, PERIOD);
        run_phase("RR           ", 0, 0,      0, 20000);
        run_phase("FP           ", 1, 0,      0, 20000);
        run_phase("MC (LO mode) ", 2, PERIOD, 0, 20000);
        run_phase("MC (HI mode) ", 2, PERIOD, 1, 20000);
        run_phase("MC no regul. ", 2, 0,      0, 20000);
        // deferred HI mode: enter it many times at random points of the period
        defer = 1;
        for (k = 0; k < 200; k = k + 1) begin           // own counter: i is used by the masters
            run_phase("", 2, PERIOD, 0, 37 + ($random & 63));
            @(negedge clk); mode_set = 1; @(negedge clk); mode_set = 0;
            while (!mode) @(negedge clk);
            defer_waits = defer_waits + 1;
            repeat (20) @(posedge clk);
        end
        $display("MC deferred   errors=%0d | %0d deferred switches, each within one period", errors, defer_waits);
        defer = 0;
        run_phase("MCFP (LO mode)", 3, PERIOD, 0, 20000);
        run_phase("MCFP (HI mode)", 3, PERIOD, 1, 20000);
        run_phase("MCFP no regul.", 3, 0,      0, 20000);
        // bursts: LO masters issue bursts of 1..8 beats (lock)
        bursts = 1;
        run_phase("RR burst      ", 0, 0,      0, 20000);
        run_phase("FP burst      ", 1, 0,      0, 20000);
        // R13: HI waits at most one 8-beat burst + one transfer
        if (maxwait[0] > 9 * LAT) begin errors=errors+1; $display("R13 FAIL HI waited %0d > %0d", maxwait[0], 9 * LAT); end
        run_phase("MCFP burst LO ", 3, PERIOD, 0, 20000);
        run_phase("MCFP burst HI ", 3, PERIOD, 1, 20000);
        bursts = 0;
        if (errors == 0) $display("PASS: all arbiter rules held");
        else             $display("FAIL: %0d rule violations", errors);
        $finish;
    end
endmodule
