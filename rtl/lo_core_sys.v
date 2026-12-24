// lo_core_sys.v — an LO-criticality core as a bus master (second core).
//
// A second RV32IM single-cycle core (rtl/core/riscv_core.v) with its own local
// RAM (code, stack, private data: TCM-like, 1 cycle) and the same core_port as
// the HI core: loads/stores to 0x2xxx_xxxx go to the shared memory through the
// crossbar, as master <g> of mc_soc. It has no interrupts and no access to the
// HI core's devices (mc_regs, budget monitor, CLINT).
//
// LO core memory map
//   0x0000_0000 ..  local RAM, RAM_WORDS words (program loaded by the testbench)
//   0x1000_0000  w  putc  (ignored)
//   0x1000_0004  w  halt  (the core stops; halted = 1)
//   0x1000_0008  w  report (rep_valid pulse, rep_data = value: e.g. iterations done)
//   0x2xxx_xxxx     shared memory (crossbar)
// en = 0 holds the core in reset (the testbench's LO mask bit of this master).

module lo_core_sys #(
    parameter RAM_WORDS = 16384
)(
    input             clk,
    input             reset,
    input             en,
    // bus master
    output            bus_req,
    output     [31:0] bus_addr,
    output            bus_we,
    output     [31:0] bus_wdata,
    output     [3:0]  bus_be,
    input             bus_gnt,
    input             bus_ack,
    input      [31:0] bus_rdata,
    // observation
    output reg        rep_valid,
    output reg [31:0] rep_data,
    output reg        halted,
    output            stalled       // waiting for the shared memory this cycle
);
    wire        rst = reset | ~en | halted;
    wire [31:0] imem_addr, imem_rdata;
    wire        dmem_we, dmem_req, dmem_wr, dmem_wait;
    wire [31:0] dmem_addr, dmem_wdata, dmem_rdata;
    wire [3:0]  dmem_be;
    wire        core_halted;

    riscv_core cpu(
        .clk(clk), .reset(rst),
        .imem_addr(imem_addr), .imem_rdata(imem_rdata),
        .dmem_we(dmem_we), .dmem_addr(dmem_addr),
        .dmem_wdata(dmem_wdata), .dmem_be(dmem_be), .dmem_rdata(dmem_rdata),
        .dmem_req(dmem_req), .dmem_wr(dmem_wr), .dmem_wait(dmem_wait),
        .irq_msip(1'b0), .irq_mtip(1'b0), .irq_meip(1'b0),
        .pc_current(), .irq_en(), .irq_handler(), .irq_direct(),
        .rf_we(), .rf_rd(), .rf_wdata(),
        .halted(core_halted)
    );

    wire is_shared;
    assign stalled = en & ~halted & dmem_wait;
    core_port port(
        .clk(clk), .reset(rst),
        .dmem_req(dmem_req), .dmem_wr(dmem_wr), .dmem_addr(dmem_addr),
        .dmem_wdata(dmem_wdata), .dmem_be(dmem_be),
        .is_shared(is_shared), .dmem_wait(dmem_wait),
        .bus_req(bus_req), .bus_addr(bus_addr), .bus_we(bus_we),
        .bus_wdata(bus_wdata), .bus_be(bus_be),
        .bus_gnt(bus_gnt), .bus_ack(bus_ack)
    );

    /* verilator lint_off UNDRIVEN */   // filled by the testbench (+LOHEX)
    reg [31:0] ram [0:RAM_WORDS-1];
    /* verilator lint_on UNDRIVEN */
    assign imem_rdata = ram[imem_addr[31:2] & (RAM_WORDS-1)];
    wire        is_local = (dmem_addr < RAM_WORDS * 4);
    wire        is_io    = (dmem_addr[31:24] == 8'h10);
    wire [31:0] widx     = dmem_addr[31:2] & (RAM_WORDS-1);
    assign dmem_rdata = is_shared ? bus_rdata : is_local ? ram[widx] : 32'd0;

    always @(posedge clk) begin
        if (dmem_we && is_local) begin
            if (dmem_be[0]) ram[widx][7:0]   <= dmem_wdata[7:0];
            if (dmem_be[1]) ram[widx][15:8]  <= dmem_wdata[15:8];
            if (dmem_be[2]) ram[widx][23:16] <= dmem_wdata[23:16];
            if (dmem_be[3]) ram[widx][31:24] <= dmem_wdata[31:24];
        end
    end

    always @(posedge clk) begin
        if (reset) begin
            rep_valid <= 1'b0; rep_data <= 0; halted <= 1'b0;
        end else begin
            rep_valid <= en && !halted && dmem_we && is_io && dmem_addr[7:0] == 8'h08;
            if (en && !halted && dmem_we && is_io && dmem_addr[7:0] == 8'h08) rep_data <= dmem_wdata;
            if (en && (core_halted || (dmem_we && is_io && dmem_addr[7:0] == 8'h04))) halted <= 1'b1;
        end
    end
endmodule
