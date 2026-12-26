// fpga_local_mem.v -- the HI core's local RAM and the LA-ST side table, built
// from synchronous block RAM (PolarFire LSRAM), for the FPGA build (FPGA).
//
// The simulation model (mc_soc.v) reads both combinationally in the cycle the
// address appears. Block RAM registers the address, so this module keeps the
// same cycle behaviour with two read timings:
//   port A (posedge clk): instruction fetch and the side-table entry of the
//          PC. The address is the PC register's D input (imem_addr_next), so
//          the word of the PC is ready at the start of the cycle the PC holds
//          it. The loader writes side-table entries through this port.
//   port B (negedge clk): data loads/stores of the core, and the side-table
//          entry of the interrupt handler. Their addresses settle in the first
//          half of the cycle; the read data is back before the next posedge,
//          and a store lands before the next fetch, as in the model. While the
//          core is held in reset the loader writes the RAM through this port.
// ST_NEG = 1 (Ibex): the side-table entry is read at the negative edge, at
//          st_addr (the PC in ID/EX, a register), as the handler entry is.
// ST_FULL = 1: both table entries are read at the positive edge, so that the
//          lookahead has the whole cycle: the entry of the PC at st_addr, which
//          must then be the PC of the next cycle, and the handler entry at the
//          current handler address. In the cycle after the handler address has
//          changed, that entry is still the old one, so its q bit reads as 0.
// Every array is split into byte lanes so that synthesis infers block RAM with
// byte writes from plain Verilog.
module fpga_local_mem #(
    parameter WORDS = 32768,                // 128 KB, as tb_mc_soc
    parameter ST_NEG = 0,
    parameter ST_FULL = 0
)(
    input             clk,
    input             reset,
    // port A
    input      [31:0] fetch_addr_next,      // byte address
    output reg [31:0] fetch_data,
    input      [31:0] st_addr,              // byte address of the entry (ST_NEG = 1)
    output reg [33:0] st_entry,
    // port B
    input      [31:0] d_addr,               // byte address
    input             d_we,
    input      [3:0]  d_be,
    input      [31:0] d_wdata,
    output reg [31:0] d_rdata,
    input      [31:0] st_haddr,             // byte address of the handler entry
    output     [33:0] st_hentry,
    // loader (port A, only while reset)
    input             ld_ram_we,
    input             ld_st_we,
    input      [31:0] ld_widx,              // word index
    input      [31:0] ld_wdata,
    input      [1:0]  ld_wdata_hi,          // side table bits 33:32
    output reg [31:0] ld_rdata              // read-back of the word at ld_widx (port B, in reset)
);
    localparam AW = $clog2(WORDS);
    reg [7:0]  m0 [0:WORDS-1];
    reg [7:0]  m1 [0:WORDS-1];
    reg [7:0]  m2 [0:WORDS-1];
    reg [7:0]  m3 [0:WORDS-1];
    reg [33:0] st [0:WORDS-1];

    wire [AW-1:0] fa = fetch_addr_next[AW+1:2];
    wire [AW-1:0] la = ld_widx[AW-1:0];
    wire [AW-1:0] aa = ld_st_we ? la : (ST_NEG || ST_FULL) ? st_addr[AW+1:2] : fa;
    wire [AW-1:0] da = reset ? la : d_addr[AW+1:2];
    wire [AW-1:0] ha = st_haddr[AW+1:2];

    // ---- port A ----
    always @(posedge clk) fetch_data <= {m3[fa], m2[fa], m1[fa], m0[fa]};
    generate if (ST_NEG && !ST_FULL) begin : g_st_neg
        always @(negedge clk) begin
            if (ld_st_we) st[aa] <= {ld_wdata_hi, ld_wdata};
            st_entry <= st[aa];
        end
    end else begin : g_st_pos
        always @(posedge clk) begin
            if (ld_st_we) st[aa] <= {ld_wdata_hi, ld_wdata};
            st_entry <= st[aa];
        end
    end endgenerate

    // ---- port B ----
    // the loader writes the RAM through port B while the core is in reset;
    // the core's own stores are blocked then
    wire        we  = reset ? ld_ram_we : d_we;
    wire [3:0]  wbe = reset ? 4'hF : d_be;
    wire [31:0] wd  = reset ? ld_wdata : d_wdata;
    always @(negedge clk) begin
        if (we & wbe[0]) m0[da] <= wd[7:0];
        if (we & wbe[1]) m1[da] <= wd[15:8];
        if (we & wbe[2]) m2[da] <= wd[23:16];
        if (we & wbe[3]) m3[da] <= wd[31:24];
        d_rdata <= {m3[da], m2[da], m1[da], m0[da]};
    end
    generate if (ST_FULL) begin : g_h_pos
        reg [33:0]   h;
        reg [AW-1:0] ha_q;
        always @(posedge clk) begin h <= st[ha]; ha_q <= ha; end
        assign st_hentry = {h[33], h[32] & (ha_q == ha), h[31:0]};
    end else begin : g_h_neg
        reg [33:0] h;
        always @(negedge clk) h <= st[ha];
        assign st_hentry = h;
    end endgenerate
    always @(*) ld_rdata = d_rdata;
endmodule
