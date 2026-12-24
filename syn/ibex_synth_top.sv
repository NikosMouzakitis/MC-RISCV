// ibex_synth_top.sv -- Ibex (v2.1.0) as configured for MC-RISCV (rtl/ibex_hi_core.sv),
// for logic-cost synthesis only (scripts/ibex_cost.py): the same ibex_top
// parameters, the same tie-offs, the buses on ports, no RVFI.
module ibex_synth_top (
    input  logic        clk_i,
    input  logic        rst_ni,
    output logic        instr_req_o,
    input  logic        instr_rvalid_i,
    output logic [31:0] instr_addr_o,
    input  logic [31:0] instr_rdata_i,
    output logic        data_req_o,
    input  logic        data_gnt_i,
    input  logic        data_rvalid_i,
    output logic        data_we_o,
    output logic [3:0]  data_be_o,
    output logic [31:0] data_addr_o,
    output logic [31:0] data_wdata_o,
    input  logic [31:0] data_rdata_i,
    input  logic        irq_software_i,
    input  logic        irq_timer_i,
    input  logic        irq_external_i,
    output logic        core_sleep_o
);
    ibex_top #(
        .RV32M           (ibex_pkg::RV32MFast),
        .RV32B           (ibex_pkg::RV32BNone),
        .RegFile         (ibex_pkg::RegFileFF),
        .WritebackStage  (1'b0),
        .ICache          (1'b0),
        .BranchPredictor (1'b0),
        .SecureIbex      (1'b0)
    ) u_top (
        .clk_i                 (clk_i),
        .rst_ni                (rst_ni),
        .test_en_i             (1'b0),
        .ram_cfg_i             ('0),
        .hart_id_i             (32'h0),
        .boot_addr_i           (32'hFFFF_FF00),
        .instr_req_o           (instr_req_o),
        .instr_gnt_i           (instr_req_o),
        .instr_rvalid_i        (instr_rvalid_i),
        .instr_addr_o          (instr_addr_o),
        .instr_rdata_i         (instr_rdata_i),
        .instr_rdata_intg_i    (7'h0),
        .instr_err_i           (1'b0),
        .data_req_o            (data_req_o),
        .data_gnt_i            (data_gnt_i),
        .data_rvalid_i         (data_rvalid_i),
        .data_we_o             (data_we_o),
        .data_be_o             (data_be_o),
        .data_addr_o           (data_addr_o),
        .data_wdata_o          (data_wdata_o),
        .data_wdata_intg_o     (),
        .data_rdata_i          (data_rdata_i),
        .data_rdata_intg_i     (7'h0),
        .data_err_i            (1'b0),
        .irq_software_i        (irq_software_i),
        .irq_timer_i           (irq_timer_i),
        .irq_external_i        (irq_external_i),
        .irq_fast_i            (15'h0),
        .irq_nm_i              (1'b0),
        .scramble_key_valid_i  (1'b0),
        .scramble_key_i        ('0),
        .scramble_nonce_i      ('0),
        .scramble_req_o        (),
        .debug_req_i           (1'b0),
        .crash_dump_o          (),
        .double_fault_seen_o   (),
        .fetch_enable_i        (ibex_pkg::IbexMuBiOn),
        .alert_minor_o         (),
        .alert_major_internal_o(),
        .alert_major_bus_o     (),
        .core_sleep_o          (core_sleep_o),
        .scan_rst_ni           (1'b1)
    );
endmodule

// The Ibex-specific part of LA-ST+irq: the side-table check (lookahead_st,
// IRQ = 1) plus the two signals the Ibex adaptation adds: the claim only while
// ID/EX holds a valid instruction, and "one known entry" (mie = MTIE only).
module la_st_irq_ibex (
    input  logic [33:0] entry,
    input  logic [33:0] hentry,
    input  logic [31:0] safe_in,
    input  logic        irq_en,
    input  logic        instr_valid_id,
    input  logic        mie_sw, mie_timer, mie_ext,
    input  logic [14:0] mie_fast,
    output logic        hi_quiet
);
    logic q;
    lookahead_st #(.IRQ(1)) u_st (.entry(entry), .hentry(hentry), .safe_in(safe_in), .irq_en(irq_en),
        .irq_direct(mie_timer & ~mie_sw & ~mie_ext & ~|mie_fast), .hi_quiet(q));
    assign hi_quiet = instr_valid_id & q;
endmodule
