// tb_fpga.v -- drives rtl/fpga/mc_fpga_top.v only through its APB port, the
// way the host software on the board will: load the program and the side
// table, clear the shared memory, configure, run, read the counters and the
// console. Prints the same RESULT line as tb_mc_soc.v (the keys the hardware
// measures), so scripts/fpga_check.py can compare the FPGA build with the
// simulation model run by run.
//
// Plusargs: +HEX +STAB +POLICY +PERIOD +BUDGET +MODE +DEFER +HIBUDGET +LO +GAP
//   +MAXCYC +CLO +BMCFG +LAPRED +CREDIT +PACE, as tb_mc_soc.v, and
//   +PREHEX=file [+PRESTAB=file]: run this program first, without reporting
//   it, so that the measured run starts from the state a previous run leaves
//   on the board (block RAM, register file and generators are not reset).
`timescale 1ns/1ps
module tb_fpga;
    parameter LAT = 4;
    localparam RAM_WORDS = 32768, SH_WORDS = 32768;

    reg clk = 0, presetn = 0;
    always #5 clk = ~clk;

    reg         psel = 0, penable = 0, pwrite = 0;
    reg  [19:0] paddr = 0;
    reg  [31:0] pwdata = 0;
    wire [31:0] prdata;
    wire        pready, pslverr, led_run, led_done;

`ifdef CDC
    // the Icicle build: APB on clk (50 MHz there), the SoC on its own clock
    // mclk; the half period here is not a multiple of clk's, to vary the phase
    reg mclk = 0;
    always #11.3 mclk = ~mclk;
    mc_apb_cdc #(.LAT(LAT), .RAM_WORDS(RAM_WORDS)) cdc(
        .pclk(clk), .presetn(presetn), .psel(psel), .penable(penable), .pwrite(pwrite),
        .paddr({12'd0, paddr}), .pwdata(pwdata), .prdata(prdata), .pready(pready), .pslverr(pslverr),
        .mclk(mclk), .led_run(led_run), .led_done(led_done)
    );
`define DUT cdc.top
`define DCLK mclk
`else
    mc_fpga_top #(.LAT(LAT), .RAM_WORDS(RAM_WORDS)) dut(
        .clk(clk), .presetn(presetn), .psel(psel), .penable(penable), .pwrite(pwrite),
        .paddr(paddr), .pwdata(pwdata), .prdata(prdata), .pready(pready), .pslverr(pslverr),
        .led_run(led_run), .led_done(led_done)
    );
`define DUT dut
`define DCLK clk
`endif

    task apb_wr(input [19:0] a, input [31:0] d);
        begin
            @(posedge clk); #1 psel = 1; penable = 0; pwrite = 1; paddr = a; pwdata = d;
            @(posedge clk); #1 penable = 1;
            #1 while (!pready) begin @(posedge clk); #1; end
            @(posedge clk); #1 psel = 0; penable = 0; pwrite = 0;
        end
    endtask
    reg [31:0] rdv;
    task apb_rd(input [19:0] a);
        begin
            @(posedge clk); #1 psel = 1; penable = 0; pwrite = 0; paddr = a;
            @(posedge clk); #1 penable = 1;
            #1 while (!pready) begin @(posedge clk); #1; end
            rdv = prdata;
            @(posedge clk); #1 psel = 0; penable = 0;
        end
    endtask

    reg [31:0] img  [0:RAM_WORDS-1];
    reg [33:0] simg [0:RAM_WORDS-1];
    reg [8*256-1:0] hexfile, stabfile, prehex, prestab;
    integer i, policy, period, budget, mode, defer, hibudget, lo, gap, clo, bmcfg, lapred, credit, pace;
    reg [63:0] maxcyc;
    reg has_stab, has_pre;

    task load(input [8*256-1:0] hx, input [8*256-1:0] stf, input hs);
        begin
            apb_wr(20'h80000, 0);                                  // hold the SoC in reset
            for (i = 0; i < RAM_WORDS; i = i + 1) img[i] = 32'h00000013;
            $readmemh(hx, img);
            for (i = 0; i < RAM_WORDS; i = i + 1) simg[i] = 34'd0;
            if (hs) $readmemh(stf, simg);
            for (i = 0; i < RAM_WORDS; i = i + 1) apb_wr(i * 4, img[i]);
            for (i = 0; i < RAM_WORDS; i = i + 1) begin
                if (i == 0 || simg[i][33:32] != simg[i-1][33:32]) apb_wr(20'h80010, simg[i][33:32]);
                apb_wr(20'h20000 + i * 4, simg[i][31:0]);
            end
            for (i = 0; i < SH_WORDS; i = i + 1) apb_wr(20'h40000 + i * 4, 0);
        end
    endtask

    task configure;
        begin
            apb_wr(20'h80008, maxcyc[31:0]); apb_wr(20'h8000C, maxcyc[63:32]);
            apb_wr(20'h80020, policy); apb_wr(20'h80024, period); apb_wr(20'h80028, budget);
            apb_wr(20'h8002C, mode);   apb_wr(20'h80030, defer);  apb_wr(20'h80034, clo);
            apb_wr(20'h80038, bmcfg | ($test$plusargs("LAOUT") ? 16 : 0));  apb_wr(20'h8003C, lapred); apb_wr(20'h80040, credit);
            apb_wr(20'h80044, pace);   apb_wr(20'h80048, lo);     apb_wr(20'h8004C, gap);
            apb_wr(20'h80050, hibudget >= 0 ? (32'h8000_0000 | hibudget) : 0);
        end
    endtask

    task drain(input show);
        begin
            rdv = 32'h100;
            while (rdv[8]) begin
                apb_rd(20'h80200);
                if (rdv[8] && show) $write("%c", rdv[7:0]);
            end
        end
    endtask

    task run_it(input show);
        begin
            apb_wr(20'h80000, 1);
            rdv = 0;
            while (!rdv[2]) begin
                repeat (200) @(posedge clk);
                drain(show);
                apb_rd(20'h80004);
            end
            drain(show);
        end
    endtask

    // +RECLOG=file: the records the hardware CRC consumes, as the +COMMIT trace
    integer frec = 0;
    reg [8*256-1:0] recfile;
    initial if ($value$plusargs("RECLOG=%s", recfile)) frec = $fopen(recfile, "w");
    always @(posedge `DCLK) if (frec && `DUT.meas.rec_v)
        $fdisplay(frec, "%h %h %0d %h", `DUT.meas.rec_pc, `DUT.meas.rec_ins, `DUT.meas.rec_rd, `DUT.meas.rec_val);

    reg [31:0] c [0:28];
    reg [31:0] status, exitc;
    initial begin
        if (!$value$plusargs("HEX=%s", hexfile)) hexfile = "sw/hi_task.hex";
        has_stab = $value$plusargs("STAB=%s", stabfile);
        if (!$value$plusargs("POLICY=%d", policy)) policy = 0;
        if (!$value$plusargs("PERIOD=%d", period)) period = 100;
        if (!$value$plusargs("BUDGET=%d", budget)) budget = 4;
        if (!$value$plusargs("MODE=%d",   mode))   mode   = 0;
        if (!$value$plusargs("DEFER=%d",  defer))  defer  = 0;
        if (!$value$plusargs("HIBUDGET=%d", hibudget)) hibudget = -1;
        if (!$value$plusargs("LO=%d",     lo))     lo     = 14;
        if (!$value$plusargs("GAP=%d",    gap))    gap    = 0;
        if (!$value$plusargs("MAXCYC=%d", maxcyc)) maxcyc = 2000000;
        if (!$value$plusargs("CLO=%d",    clo))    clo    = 32'h7fffffff;
        if (!$value$plusargs("BMCFG=%d",  bmcfg))  bmcfg  = 0;
        if (!$value$plusargs("LAPRED=%d", lapred)) lapred = 0;
        if (!$value$plusargs("CREDIT=%d", credit)) credit = 0;
        if (!$value$plusargs("PACE=%d",   pace))   pace   = 0;

        repeat (3) @(posedge clk); #1 presetn = 1;
        if ($value$plusargs("PREHEX=%s", prehex)) begin
            has_pre = $value$plusargs("PRESTAB=%s", prestab);   // first: it sets prestab
            load(prehex, prestab, has_pre);
            configure;
            run_it(0);
        end
        load(hexfile, stabfile, has_stab);
        configure;
        run_it(1);

        apb_rd(20'h80004); status = rdv;
        apb_rd(20'h80014); exitc = rdv;
        for (i = 0; i < 29; i = i + 1) begin apb_rd(20'h80100 + i * 4); c[i] = rdv; end
        $display("");
        $display("---- %0s after %0d cycles, exit code %0d ----", status[0] ? "halted" : "TIMEOUT",
                 {c[1], c[0]}, exitc);
        if (status[3]) $display("WARNING: console overflow");
        $display("RESULT lat=%0d policy=%0d period=%0d budget=%0d mode=%0d lo=%0d gap=%0d halted=%0d exit=%0d cycles=%0d jobs=%0d job_min=%0d job_max=%0d hi_lat_max=%0d lo_acc=%0d job_acc=%0d clo=%0d bmcfg=%0d ovr=%0d switches=%0d irqs=%0d irq_lat_max=%0d credit=%0d pace=%0d lo_job=%0d lo_job_min=%0d lo_wait_max=%0d stall_max=%0d alone_max=%0d lo_free=%0d quiet_pct=%0d oracle_pct=%0d lapred=%0d unsound=%0d job_acc_in=%0d isr_cyc_max=%0d isr_acc_max=%0d quiet_n=%0d oracle_n=%0d run_n=%0d crc=%08h",
                 LAT, policy, period, budget, mode, lo, gap, status[0], exitc, {c[1], c[0]},
                 c[2], c[2] ? c[3] : 0, c[4], c[11], c[7], c[9], clo, bmcfg, c[26], c[27], c[22], c[23],
                 credit, pace, c[12], c[13], c[14], c[15], c[16], c[17],
                 c[19] ? $rtoi(100.0 * c[18] / c[19]) : 0, c[19] ? $rtoi(100.0 * c[20] / c[19]) : 0,
                 lapred, c[21], c[10], c[24], c[25], c[18], c[20], c[19], c[28]);
        $finish;
    end
endmodule
