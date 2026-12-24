// tb_xbar.v — unit test of mc_xbar (NB banks, one mc_arbiter each) with random traffic.
//
// N random masters (master 0 = HI, the rest LO), each with one access in flight
// at most, to random banks. Every cycle the testbench checks:
//   X1 per bank at most one transfer in flight, and a grant only on a free bank
//   X2 a grant only to a master that requests, and to at most one bank
//   X3 an ack only reaches a master with a transfer in flight, exactly once
//   X4 data: each master writes its own word in every bank and reads it back
//      intact (a read from bank b returns what this master last wrote there)
//   X5 FP / MCFP: no LO grant in a bank while the HI master requests that bank
//   X6 parallelism: transfers in different banks overlap (counted, must be > 0
//      for NB > 1 and 0 for NB = 1)
//   (masters change their address while a transfer is in flight: the ack and
//    data must still come from the bank of the grant)
//   X7 work-conserving per bank: a requesting HI master is never left waiting
//      on a free bank (policy FP)
// Parameter NB (plusarg-free: build once per NB, see the Makefile).
`timescale 1ns/1ps
module tb_xbar;
    parameter NB = 2;
    localparam N = 4, BW = 16, PW = 16, LAT = 3, WORDS = 64, BANK_SHIFT = 8;   // 256 B per bank

    reg clk = 0, reset = 1;
    always #5 clk = ~clk;

    reg  [N-1:0]    req, we;
    reg  [N*32-1:0] addr, wdata;
    wire [N*4-1:0]  be = {N{4'hF}};
    wire [N-1:0]    gnt, ack;
    wire [N*32-1:0] rdata;
    reg  [1:0]      policy;
    wire            mode, lo_on_bus;
    wire [NB-1:0]   bank_busy;
    wire [NB*8-1:0] bank_owner;

    mc_xbar #(.N(N), .NB(NB), .LAT(LAT), .BW(BW), .PW(PW), .WORDS(WORDS), .BANK_SHIFT(BANK_SHIFT)) dut(
        .clk(clk), .reset(reset),
        .req(req), .addr(addr), .we(we), .wdata(wdata), .be(be),
        .gnt(gnt), .ack(ack), .rdata(rdata),
        .cfg_policy(policy), .cfg_crit(4'b0001), .cfg_period(16'd0), .cfg_budget({N*BW{1'b0}}),
        .cfg_defer(1'b0), .lo_block(1'b0), .lo_free_bank({NB{1'b0}}), .lock({N{1'b0}}), .req_en({NB*N{1'b1}}), .la_mode(1'b0),
        .mode_set(1'b0), .mode_clr(1'b0), .mode(mode),
        .bank_busy(bank_busy), .bank_owner(bank_owner), .lo_on_bus(lo_on_bus));

    // ---------------- random masters ----------------
    integer st [0:N-1];                 // 0 idle, 1 requesting, 2 in flight
    integer tb [0:N-1];                 // bank of the request / transfer
    reg        is_rd [0:N-1];
    reg [31:0] last_w [0:N-1][0:7];     // last value master m wrote in bank b
    reg        wrote  [0:N-1][0:7];
    integer i, b, errors = 0, overlap = 0, xfers = 0;

    task automatic new_request(input integer m);
        integer bk;
        begin
            bk = $urandom % NB;
            st[m] <= 1; tb[m] <= bk; req[m] <= 1;
            we[m] <= $urandom & 1;
            addr[m*32 +: 32]  <= 32'h2000_0000 + (bk << BANK_SHIFT) + m * 4;   // own word in bank bk
            wdata[m*32 +: 32] <= $urandom;
        end
    endtask

    always @(posedge clk) if (!reset) begin
        for (i = 0; i < N; i = i + 1)
            case (st[i])
                0: if (($urandom & 255) < 200) new_request(i);
                1: if (gnt[i]) begin
                       st[i] <= 2; req[i] <= 0; is_rd[i] <= !we[i];
                       if (we[i]) begin last_w[i][tb[i]] <= wdata[i*32 +: 32]; wrote[i][tb[i]] <= 1; end
                   end
                // in flight: the address is free to change (the bank latched it at
                // the grant), so scribble it over all banks to check the routing
                2: if (!ack[i]) addr[i*32 +: 32] <= 32'h2000_0000 + (($urandom % NB) << BANK_SHIFT) + i * 4;
                   else begin
                       if (is_rd[i] && wrote[i][tb[i]] && rdata[i*32 +: 32] !== last_w[i][tb[i]]) begin
                           errors = errors + 1;
                           $display("X4 FAIL t=%0t m%0d bank %0d read %h expected %h", $time, i, tb[i], rdata[i*32 +: 32], last_w[i][tb[i]]);
                       end
                       st[i] <= 0; xfers = xfers + 1;
                       if (($urandom & 255) < 200) new_request(i);
                   end
            endcase
    end

    // ---------------- checks ----------------
    wire [NB-1:0] bfree;               // bank can take a grant this cycle
    genvar gb;
    generate for (gb = 0; gb < NB; gb = gb + 1) begin : g_free
        assign bfree[gb] = !dut.bank[gb].arb.busy || dut.bank[gb].arb.m_ack;
    end endgenerate
    integer nbusy, m2;
    always @(negedge clk) if (!reset) begin
        // X2
        if ((gnt & ~req) != 0) begin errors = errors + 1; $display("X2 FAIL t=%0t gnt=%b req=%b", $time, gnt, req); end
        // X1: grants per bank this cycle <= 1, and only on a free bank (or one finishing)
        for (b = 0; b < NB; b = b + 1) begin
            nbusy = 0;
            for (m2 = 0; m2 < N; m2 = m2 + 1) if (gnt[m2] && tb[m2] == b) nbusy = nbusy + 1;
            if (nbusy > 1) begin errors = errors + 1; $display("X1 FAIL t=%0t bank %0d: %0d grants", $time, b, nbusy); end
            if (nbusy == 1 && !bfree[b]) begin
                errors = errors + 1; $display("X1 FAIL t=%0t bank %0d granted while busy", $time, b);
            end
        end
        // X3
        for (m2 = 0; m2 < N; m2 = m2 + 1)
            if (ack[m2] && st[m2] != 2) begin errors = errors + 1; $display("X3 FAIL t=%0t m%0d", $time, m2); end
        // X5 / X7 (fixed-priority selection)
        if (policy[0])
            for (b = 0; b < NB; b = b + 1)
                if (req[0] && tb[0] == b) begin
                    for (m2 = 1; m2 < N; m2 = m2 + 1)
                        if (gnt[m2] && tb[m2] == b) begin errors = errors + 1; $display("X5 FAIL t=%0t bank %0d m%0d", $time, b, m2); end
                    if (bfree[b] && !gnt[0]) begin
                        errors = errors + 1; $display("X7 FAIL t=%0t bank %0d HI left waiting", $time, b);
                    end
                end
        // X6
        nbusy = 0;
        for (b = 0; b < NB; b = b + 1) if (bank_busy[b]) nbusy = nbusy + 1;
        if (nbusy > 1) overlap = overlap + 1;
    end

    integer p, e0;
    initial begin
        req = 0; we = 0; addr = 0; wdata = 0; policy = 0;
        for (i = 0; i < N; i = i + 1) begin st[i] = 0; tb[i] = 0; for (b = 0; b < 8; b = b + 1) wrote[i][b] = 0; end
        repeat (3) @(posedge clk); reset = 0;
        for (p = 0; p < 4; p = p + 1) begin
            e0 = errors; xfers = 0; overlap = 0;
            policy = (p == 3) ? 2'd3 : p[1:0];      // RR, FP, MC, MCFP
            repeat (30000) @(posedge clk);
            $display("NB=%0d policy %0d: errors=%0d transfers=%0d cycles with >1 bank busy=%0d",
                     NB, policy, errors - e0, xfers, overlap);
            if ((NB > 1) != (overlap > 0)) begin errors = errors + 1; $display("X6 FAIL NB=%0d overlap=%0d", NB, overlap); end
        end
        if (errors == 0) $display("PASS: all crossbar rules held (NB=%0d)", NB);
        else             $display("FAIL: %0d rule violations (NB=%0d)", errors, NB);
        $finish;
    end
endmodule
