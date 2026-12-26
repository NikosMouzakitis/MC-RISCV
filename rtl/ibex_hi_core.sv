// ibex_hi_core.sv — lowRISC Ibex (third_party/ibex, v2.1.0, unmodified) as the
// HI core, behind the same port list as rtl/core/riscv_core.v, so mc_soc.v and
// the rest of the SoC do not change (build with +define+IBEX_CORE).
//
// Ibex: in order, 2 stages (IF, ID/EX), RV32IMC, OBI memory ports with at most
// one outstanding data request. Configuration: RV32MFast, no icache, no PMP,
// no writeback stage, no branch predictor, not SecureIbex.
//
// Instruction port: the private local RAM answers every request in the next
// cycle (gnt = req, rvalid one cycle later). Ibex resets to boot_addr + 0x80;
// with boot_addr = 0xFFFF_FF00 the first fetch is 0xFFFF_FF80, where a one-word
// boot ROM holds `jalr x0, 0(x0)` and jumps to the program at 0, so programs
// keep the same link address as for the single-cycle core. Any other fetch in
// 0xFFFF_FFxx (e.g. a trap before software set mtvec) reads `j .` and flags
// `halted`.
//
// Data port -> the single-cycle core's dmem interface (dmem_req/addr/wdata/be,
// dmem_wait): the request is granted in the cycle in which dmem_wait is low
// (local RAM and MMIO: at once; shared memory: in the ack cycle of core_port),
// and the read data is returned one cycle later with rvalid.
//
// Observation (testbench and request lookahead; read through hierarchical
// references, so the Ibex sources stay untouched):
//   rv_*        RVFI retirement port (needs +define+RVFI)
//   pc_current  PC of the instruction in ID/EX (la_valid: it is valid)
//   irq_en      mstatus.MIE; irq_handler = the timer vector slot (Ibex is
//               vectored only); irq_direct = only the timer is enabled in mie
//   rf_*        register file write port
// The program ends with ebreak (as on the single-cycle core): `halted` is set
// when an ebreak retires.
//
// FPGA build (+define+FPGA, rtl/fpga): imem_rdata comes from block RAM that
// already registers the fetch address (the word of the previous cycle's
// instr_addr, which is what instr_rdata_q holds here in simulation); the
// lookahead and measurement signals leave through ports instead of
// hierarchical references from mc_soc; and Ibex's clock gate is replaced by a
// plain wire (rtl/fpga/prim_clock_gating.sv). The gate stops the core only
// while it sleeps (WFI, which no program uses) and in the first cycle after
// reset, when core_busy_q is still reset; that cycle is reproduced by
// releasing Ibex's reset one cycle later.

module ibex_hi_core (
    input             clk,
    input             reset,
    output     [31:0] imem_addr,
    input      [31:0] imem_rdata,
    output            dmem_we,
    output     [31:0] dmem_addr,
    output     [31:0] dmem_wdata,
    output     [3:0]  dmem_be,
    input      [31:0] dmem_rdata,
    output            dmem_req,
    output            dmem_wr,
    input             dmem_wait,
    input             irq_msip,
    input             irq_mtip,
    input             irq_meip,
    output     [31:0] pc_current,
    output            irq_en,
    output     [31:0] irq_handler,
    output            irq_direct,
    output            rf_we,
    output     [4:0]  rf_rd,
    output     [31:0] rf_wdata,
`ifdef FPGA
    output            la_valid,
    output     [31:0] la_pc_next,      // value of pc_current in the next cycle
    output            obs_retire,      // an instruction retires (RVFI; boot ROM excluded)
    output     [31:0] obs_pc,
    output     [31:0] obs_instr,
    output     [4:0]  obs_rd,
    output     [31:0] obs_wval,
    output            obs_take_irq,
    output            obs_irq_pending,
    output            obs_mret,        // an mret retires
    output            obs_isr_take,    // the controller enters IRQ_TAKEN
    output            obs_isr_end,     // a new instruction enters ID/EX
`endif
    output            halted
);
    localparam logic [31:0] BOOT_ADDR = 32'hFFFF_FF00;

    // Ibex resets asynchronously (negedge rst_ni) and gates its own clock, so a
    // reset that is already active at time 0 never reaches its flops. rst_n
    // starts at 1 and falls at the first clock edge, then follows ~reset with
    // one cycle of delay.
    logic rst_n = 1'b1;
    always_ff @(posedge clk) rst_n <= ~reset;
`ifdef FPGA
    logic rst_core_n = 1'b1;
    always_ff @(posedge clk) rst_core_n <= rst_n;
`else
    wire  rst_core_n = rst_n;
`endif

    // ---------------- instruction port ----------------
    logic        instr_req, instr_rvalid_q;
    logic [31:0] instr_addr, instr_rdata_q;
    logic        boot_hit, trap_hit;
    assign imem_addr = instr_addr;
    assign boot_hit  = instr_addr[31:8] == 24'hFFFFFF && instr_addr[7:0] == 8'h80;
    assign trap_hit  = instr_addr[31:8] == 24'hFFFFFF && instr_addr[7:0] <  8'h80;
`ifdef FPGA
    logic boot_q, rom_q;
    always_ff @(posedge clk) begin
        if (reset) begin
            instr_rvalid_q <= 1'b0; boot_q <= 1'b0; rom_q <= 1'b0;
        end else begin
            instr_rvalid_q <= instr_req;
            boot_q <= boot_hit;
            rom_q  <= instr_addr[31:8] == 24'hFFFFFF;
        end
    end
    assign instr_rdata_q = boot_q ? 32'h0000_0067 : rom_q ? 32'h0000_006f : imem_rdata;
`else
    always_ff @(posedge clk) begin
        if (reset) begin
            instr_rvalid_q <= 1'b0; instr_rdata_q <= 32'h0;
        end else begin
            instr_rvalid_q <= instr_req;
            instr_rdata_q  <= boot_hit ? 32'h0000_0067                    // jalr x0, 0(x0)
                            : instr_addr[31:8] == 24'hFFFFFF ? 32'h0000_006f // j .
                            : imem_rdata;
        end
    end
`endif

    // ---------------- data port ----------------
    logic        data_req, data_we, data_gnt, data_rvalid_q;
    logic [3:0]  data_be;
    logic [31:0] data_addr, data_wdata, data_rdata_q;
    assign dmem_req   = data_req;
    assign dmem_wr    = data_we;
    assign dmem_addr  = data_addr;
    assign dmem_wdata = data_wdata;
    assign dmem_be    = data_be;
    assign data_gnt   = data_req & ~dmem_wait;
    assign dmem_we    = data_gnt & data_we;
    always_ff @(posedge clk) begin
        if (reset) begin
            data_rvalid_q <= 1'b0; data_rdata_q <= 32'h0;
        end else begin
            data_rvalid_q <= data_gnt;
            if (data_gnt) data_rdata_q <= dmem_rdata;
        end
    end

    // ---------------- RVFI (retirement) ----------------
    logic        rv_valid, rv_trap, rv_intr;
    logic [31:0] rv_insn, rv_pc, rv_pc_next, rv_wdata;
    logic [4:0]  rv_rd;
    logic        halted_q, trapped_q;
    always_ff @(posedge clk) begin
        if (reset) begin
            halted_q <= 1'b0; trapped_q <= 1'b0;
        end else begin
            if (rv_valid && rv_insn == 32'h0010_0073) halted_q <= 1'b1;     // ebreak
            if (instr_req && trap_hit) trapped_q <= 1'b1;
        end
    end
    assign halted = halted_q | trapped_q;

    /* verilator lint_off PINCONNECTEMPTY */
    ibex_top #(
        .RV32M           (ibex_pkg::RV32MFast),
        .RV32B           (ibex_pkg::RV32BNone),
        .RegFile         (ibex_pkg::RegFileFF),
        .WritebackStage  (1'b0),
        .ICache          (1'b0),
        .BranchPredictor (1'b0),
        .SecureIbex      (1'b0)
    ) u_top (
        .clk_i                 (clk),
        .rst_ni                (rst_core_n),
        .test_en_i             (1'b0),
        .ram_cfg_i             ('0),
        .hart_id_i             (32'h0),
        .boot_addr_i           (BOOT_ADDR),
        .instr_req_o           (instr_req),
        .instr_gnt_i           (instr_req),
        .instr_rvalid_i        (instr_rvalid_q),
        .instr_addr_o          (instr_addr),
        .instr_rdata_i         (instr_rdata_q),
        .instr_rdata_intg_i    (7'h0),
        .instr_err_i           (1'b0),
        .data_req_o            (data_req),
        .data_gnt_i            (data_gnt),
        .data_rvalid_i         (data_rvalid_q),
        .data_we_o             (data_we),
        .data_be_o             (data_be),
        .data_addr_o           (data_addr),
        .data_wdata_o          (data_wdata),
        .data_wdata_intg_o     (),
        .data_rdata_i          (data_rdata_q),
        .data_rdata_intg_i     (7'h0),
        .data_err_i            (1'b0),
        .irq_software_i        (irq_msip),
        .irq_timer_i           (irq_mtip),
        .irq_external_i        (irq_meip),
        .irq_fast_i            (15'h0),
        .irq_nm_i              (1'b0),
        .scramble_key_valid_i  (1'b0),
        .scramble_key_i        ('0),
        .scramble_nonce_i      ('0),
        .scramble_req_o        (),
        .debug_req_i           (1'b0),
        .crash_dump_o          (),
        .double_fault_seen_o   (),
        .rvfi_valid            (rv_valid),
        .rvfi_order            (),
        .rvfi_insn             (rv_insn),
        .rvfi_trap             (rv_trap),
        .rvfi_halt             (),
        .rvfi_intr             (rv_intr),
        .rvfi_mode             (),
        .rvfi_ixl              (),
        .rvfi_rs1_addr         (),
        .rvfi_rs2_addr         (),
        .rvfi_rs3_addr         (),
        .rvfi_rs1_rdata        (),
        .rvfi_rs2_rdata        (),
        .rvfi_rs3_rdata        (),
        .rvfi_rd_addr          (rv_rd),
        .rvfi_rd_wdata         (rv_wdata),
        .rvfi_pc_rdata         (rv_pc),
        .rvfi_pc_wdata         (rv_pc_next),
        .rvfi_mem_addr         (),
        .rvfi_mem_rmask        (),
        .rvfi_mem_wmask        (),
        .rvfi_mem_rdata        (),
        .rvfi_mem_wdata        (),
        .rvfi_ext_pre_mip      (),
        .rvfi_ext_post_mip     (),
        .rvfi_ext_nmi          (),
        .rvfi_ext_nmi_int      (),
        .rvfi_ext_debug_req    (),
        .rvfi_ext_debug_mode   (),
        .rvfi_ext_rf_wr_suppress (),
        .rvfi_ext_mcycle       (),
        .rvfi_ext_mhpmcounters (),
        .rvfi_ext_mhpmcountersh(),
        .rvfi_ext_ic_scr_key_valid (),
        .rvfi_ext_irq_valid    (),
        .fetch_enable_i        (ibex_pkg::IbexMuBiOn),
        .alert_minor_o         (),
        .alert_major_internal_o(),
        .alert_major_bus_o     (),
        .core_sleep_o          (),
        .scan_rst_ni           (1'b1)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------- observation (hierarchical, Ibex unmodified) ----------------
    assign pc_current  = u_top.u_ibex_core.pc_id;
    // pc_id is a lookahead start only while ID/EX holds a valid instruction:
    // a valid instruction there always executes (branches resolve in ID/EX),
    // but after a taken branch pc_id is loaded with the flushed fall-through
    // for a cycle (instr_valid_id = 0), so no claim is made then.
`ifdef FPGA
    assign      la_valid   = u_top.u_ibex_core.instr_valid_id;
    assign      la_pc_next = u_top.u_ibex_core.if_stage_i.if_id_pipe_reg_we ? u_top.u_ibex_core.if_stage_i.pc_if_o
                                                                            : u_top.u_ibex_core.pc_id;
`else
    wire        la_valid   = u_top.u_ibex_core.instr_valid_id;
`endif
    assign irq_en      = u_top.u_ibex_core.csr_mstatus_mie;
    // Ibex: mtvec is vectored only. While mie enables the machine timer
    // interrupt alone (fast and NMI inputs are tied off), every interrupt
    // enters at base + 0x1C (cause 7): one known entry, as in direct mode.
    wire ibex_pkg::irqs_t mie = u_top.u_ibex_core.cs_registers_i.mie_q;
    assign irq_handler = {u_top.u_ibex_core.csr_mtvec[31:8], 8'h1C};
    assign irq_direct  = mie.irq_timer & ~mie.irq_software & ~mie.irq_external & ~|mie.irq_fast;
    assign rf_we       = u_top.u_ibex_core.rf_we_wb;
    assign rf_rd       = u_top.u_ibex_core.rf_waddr_wb;
    assign rf_wdata    = u_top.u_ibex_core.rf_wdata_wb;
    // for the testbench's interrupt statistics (same names as riscv_core)
    wire take_irq    = rv_valid & rv_intr;     // first handler instruction retires
    wire irq_pending = u_top.u_ibex_core.irq_pending_o & irq_en;
`ifdef FPGA
    // the testbench's observations (tb/tb_mc_soc.v, IBEX_CORE), for rtl/fpga/mc_meas.v
    assign obs_retire      = rv_valid && rv_pc[31:8] != 24'hFFFFFF;
    assign obs_pc          = rv_pc;
    assign obs_instr       = rv_insn;
    assign obs_rd          = rv_rd;
    assign obs_wval        = rv_wdata;
    assign obs_take_irq    = take_irq;
    assign obs_irq_pending = irq_pending;
    assign obs_mret        = rv_valid && rv_insn == 32'h3020_0073;
    assign obs_isr_take    = u_top.u_ibex_core.id_stage_i.controller_i.ctrl_fsm_cs != 4'd7
                          && u_top.u_ibex_core.id_stage_i.controller_i.ctrl_fsm_ns == 4'd7;
    assign obs_isr_end     = u_top.u_ibex_core.instr_new_id;
`endif
endmodule
