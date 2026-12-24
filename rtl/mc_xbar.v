// mc_xbar.v — shared memory in NB banks, one mc_arbiter per bank (crossbar).
//
// Every master has one access in flight at most (core_port, traffic_gen). Its
// request goes to the arbiter of the bank its address falls in:
//   bank = addr[BANK_SHIFT +: log2(NB)]      (NB = 1: always bank 0)
// so banks are contiguous regions of 2^BANK_SHIFT bytes from 0x2000_0000 (with
// the default 17: 128 KB each, the size of one bank). The grant comes from that
// bank's arbiter; ack and read data come from the bank the master was granted
// in (bank_q, registered at the grant).
//
// The banks share the configuration (policy, criticality, budgets, the monitor's
// lo_block / lo_free / la_mode and the mode switch). Each arbiter keeps its own
// state (round-robin pointer, budgets left, mode); the mode inputs are the same,
// so the modes stay equal, and mode is reported from bank 0. lo_free comes per
// bank; mc_soc.v uses one bank, so there is one bit.
//
// req_en[b*N + m] = 0 hides master m's request from bank b's arbiter (the
// master keeps it pending); mc_soc.v ties it to all ones.
//
// NB = 1 is the SoC of this repository: one arbiter, one memory, the same signals.
// The FPGA build supports NB = 1 only (one fpga_shared_mem with its loader).

module mc_xbar #(
    parameter N          = 4,
    parameter NB         = 1,
    parameter LAT        = 4,
    parameter BW         = 16,
    parameter PW         = 16,
    parameter WORDS      = 32768,    // words per bank
    parameter BANK_SHIFT = 17
)(
    input               clk,
    input               reset,
    // ---- master side ----
    input  [N-1:0]      req,
    input  [N*32-1:0]   addr,
    input  [N-1:0]      we,
    input  [N*32-1:0]   wdata,
    input  [N*4-1:0]    be,
    output [N-1:0]      gnt,
    output [N-1:0]      ack,
    output [N*32-1:0]   rdata,
    // ---- configuration (shared by all banks) ----
    input  [1:0]        cfg_policy,
    input  [N-1:0]      cfg_crit,
    input  [PW-1:0]     cfg_period,
    input  [N*BW-1:0]   cfg_budget,
    input               cfg_defer,
    input               lo_block,
    input  [NB-1:0]     lo_free_bank,   // per bank: an LO grant there cannot delay HI
    input  [NB*N-1:0]   req_en,         // per bank and master: the request may be seen
    input  [N-1:0]      lock,           // per master: burst, not the last beat (mc_arbiter)
    input               la_mode,
    input               mode_set,
    input               mode_clr,
    output              mode,
    // ---- observation ----
    output [NB-1:0]     bank_busy,
    output [NB*8-1:0]   bank_owner,  // master of the transfer in flight, per bank
    output              lo_on_bus    // some bank is serving an LO master (master != 0)
`ifdef FPGA
    ,
    input               ld_we,
    input  [31:0]       ld_widx,
    input  [31:0]       ld_wdata
`endif
);
    function integer clog2(input integer v);
        integer k; begin clog2 = 0; for (k = v - 1; k > 0; k = k >> 1) clog2 = clog2 + 1; end
    endfunction
    localparam BB = (NB > 1) ? clog2(NB) : 1;

    // bank of each master's current address, and of its access in flight
    wire [BB-1:0] bank_of [0:N-1];
    reg  [BB-1:0] bank_q  [0:N-1];
    genvar m, b;
    generate for (m = 0; m < N; m = m + 1) begin : g_m
        if (NB > 1) begin : g_sel
            assign bank_of[m] = addr[m*32 + BANK_SHIFT +: BB];
        end else begin : g_one
            assign bank_of[m] = {BB{1'b0}};
        end
    end endgenerate

    wire [N-1:0]  gnt_b   [0:NB-1];
    wire [N-1:0]  ack_b   [0:NB-1];
    wire [31:0]   rdata_b [0:NB-1];
    wire [NB-1:0] mode_b;

    generate for (b = 0; b < NB; b = b + 1) begin : bank
        wire [N-1:0] breq;
        for (m = 0; m < N; m = m + 1) begin : g_r
            assign breq[m] = req[m] && (bank_of[m] == b) && req_en[b*N + m];
        end
        wire        m_req, m_we, m_ack;
        wire [31:0] m_addr, m_wdata, m_rdata;
        wire [3:0]  m_be;
        mc_arbiter #(.N(N), .BW(BW), .PW(PW)) arb(
            .clk(clk), .reset(reset),
            .req(breq), .addr(addr), .we(we), .wdata(wdata), .be(be),
            .gnt(gnt_b[b]), .ack(ack_b[b]), .rdata(rdata_b[b]),
            .m_req(m_req), .m_addr(m_addr), .m_we(m_we), .m_wdata(m_wdata),
            .m_be(m_be), .m_ack(m_ack), .m_rdata(m_rdata),
            .cfg_policy(cfg_policy), .cfg_crit(cfg_crit), .cfg_period(cfg_period),
            .cfg_budget(cfg_budget), .cfg_defer(cfg_defer), .lo_block(lo_block), .lo_free(lo_free_bank[b]),
            .la_mode(la_mode), .mode_set(mode_set), .mode_clr(mode_clr), .lock(lock),
            .mode(mode_b[b]), .period_tick(), .budget_left()
        );
`ifdef FPGA
        fpga_shared_mem #(.WORDS(WORDS), .LAT(LAT)) smem(
            .clk(clk), .reset(reset),
            .req(m_req), .addr(m_addr), .we(m_we), .wdata(m_wdata), .be(m_be),
            .ack(m_ack), .rdata(m_rdata),
            .ld_we(ld_we), .ld_widx(ld_widx), .ld_wdata(ld_wdata)
        );
`else
        shared_mem #(.WORDS(WORDS), .LAT(LAT)) smem(
            .clk(clk), .reset(reset),
            .req(m_req), .addr(m_addr), .we(m_we), .wdata(m_wdata), .be(m_be),
            .ack(m_ack), .rdata(m_rdata)
        );
`endif
`ifdef FPGA                                           // only the testbench uses these; Synplify rejects the references
        assign bank_busy[b] = 1'b0;
        assign bank_owner[b*8 +: 8] = 8'd0;
`else
        assign bank_busy[b] = arb.busy;
        assign bank_owner[b*8 +: 8] = arb.owner;     // zero-extended
`endif
    end endgenerate

    // master side: grant from the bank addressed now, ack / data from the bank in flight
    generate for (m = 0; m < N; m = m + 1) begin : g_out
        wire [NB-1:0] g_any;
        for (b = 0; b < NB; b = b + 1) begin : g_or
            assign g_any[b] = gnt_b[b][m];
        end
        assign gnt[m] = |g_any;
        assign ack[m] = ack_b[bank_q[m]][m];
        assign rdata[m*32 +: 32] = rdata_b[bank_q[m]];
        always @(posedge clk)
            if (reset)       bank_q[m] <= {BB{1'b0}};
            else if (gnt[m]) bank_q[m] <= bank_of[m];
    end endgenerate

    assign mode = mode_b[0];
    reg lo_any;
    integer k;
    always @* begin
        lo_any = 1'b0;
        for (k = 0; k < NB; k = k + 1)
            if (bank_busy[k] && bank_owner[k*8 +: 8] != 0) lo_any = 1'b1;
    end
    assign lo_on_bus = lo_any;
endmodule
