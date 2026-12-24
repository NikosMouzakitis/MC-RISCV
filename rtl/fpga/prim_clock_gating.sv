// prim_clock_gating.sv -- FPGA build of Ibex: the core clock gate as a wire.
// Replaces third_party/ibex/dv/uvm/core_ibex/common/prim/prim_clock_gating.sv
// (a latch and an AND gate on the clock, which an FPGA should not have).
// Ibex closes the gate only while it sleeps after WFI, which no program here
// executes, and in the first cycle after reset, which rtl/ibex_hi_core.sv
// reproduces by releasing Ibex's reset one cycle later (FPGA).
module prim_clock_gating #(
  parameter bit NoFpgaGate    = 1'b0,
  parameter bit FpgaBufGlobal = 1'b1
) (
  input        clk_i,
  input        en_i,
  input        test_en_i,
  output logic clk_o
);
  logic unused_en;
  assign unused_en = en_i ^ test_en_i;
  assign clk_o = clk_i;
endmodule
