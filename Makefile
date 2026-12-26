# MC-RISCV — mixed-criticality RISC-V SoC.  See README.md for the full spec.
#
#   make test-arb      unit test of the arbiter (random traffic, rule checks)
#   make test-irq      interrupt tests on the core (runs sw/irq_test.c)
#   make sim           run the HI task on the SoC, one configuration:
#                        make sim POLICY=2 PERIOD=100 BUDGET=4 GAP=0 LO=14 MODE=0
#   make alone         the HI task with no LO traffic (the isolation reference)
#   make sweep         all policies x settings -> results/sweep.csv + table
#   make results       every experiment (policies, monitor, C_LO sweep, traces)
#   make report        figures from results/ -> results/report.html
#   make wave          sim with a VCD, opened in GTKWave
#   make lint          Verilator lint of the SoC
#   make synth         Yosys area of the arbiter (cells)
#   make clean

LAT    ?= 4
POLICY ?= 0
PERIOD ?= 100
BUDGET ?= 4
GAP    ?= 0
LO     ?= 14
MODE   ?= 0
CLO    ?= 2147483647
BMCFG  ?= 0

CORE = $(addprefix rtl/core/,riscv_core.v regfile.v alu.v alu_control.v imm_gen.v \
        agu.v lsu.v branch_unit.v csr.v muldiv.v)
RTL  = rtl/mc_soc.v rtl/mc_xbar.v rtl/mc_arbiter.v rtl/mc_regs.v rtl/budget_monitor.v rtl/clint.v rtl/core_port.v \
       rtl/traffic_gen.v rtl/lo_core_sys.v rtl/shared_mem.v rtl/lookahead.v rtl/lookahead2.v rtl/lookahead_st.v rtl/aip.v $(CORE)

TOOL   = riscv64-unknown-elf
CFLAGS = -march=rv32im_zicsr -mabi=ilp32 -nostdlib -nostartfiles -ffreestanding -O1

B = build

all: test-arb sim

$(B):
	mkdir -p $(B) results

# ---------------- software ----------------
sw/%.hex: sw/%.c sw/mc.h sw/crt0.s sw/link.ld | $(B)
	$(TOOL)-gcc $(CFLAGS) -Wl,--no-warn-rwx-segments -T sw/link.ld -o $(B)/$*.elf sw/crt0.s $<
	$(TOOL)-objdump -d $(B)/$*.elf > $(B)/$*.lst
	$(TOOL)-objcopy -O binary $(B)/$*.elf $(B)/$*.bin
	python3 scripts/bin2hex.py $(B)/$*.bin $@ > /dev/null

# software-monitor variants: sw/hi_task_sw8.hex = poll the budget every 8 samples
sw/hi_task_sw%.hex: sw/hi_task.c sw/mc.h sw/crt0.s sw/link.ld | $(B)
	$(TOOL)-gcc $(CFLAGS) -DSW_POLL=$* -Wl,--no-warn-rwx-segments -T sw/link.ld -o $(B)/hi_task_sw$*.elf sw/crt0.s $<
	$(TOOL)-objdump -d $(B)/hi_task_sw$*.elf > $(B)/hi_task_sw$*.lst
	$(TOOL)-objcopy -O binary $(B)/hi_task_sw$*.elf $(B)/hi_task_sw$*.bin
	python3 scripts/bin2hex.py $(B)/hi_task_sw$*.bin $@ > /dev/null

# interrupt-driven software monitor
sw/hi_task_irq.hex: sw/hi_task.c sw/mc.h sw/crt0.s sw/link.ld | $(B)
	$(TOOL)-gcc $(CFLAGS) -DSW_IRQ -Wl,--no-warn-rwx-segments -T sw/link.ld -o $(B)/hi_task_irq.elf sw/crt0.s $<
	$(TOOL)-objdump -d $(B)/hi_task_irq.elf > $(B)/hi_task_irq.lst
	$(TOOL)-objcopy -O binary $(B)/hi_task_irq.elf $(B)/hi_task_irq.bin
	python3 scripts/bin2hex.py $(B)/hi_task_irq.bin $@ > /dev/null

# critical-section variants (E5): blocks of K samples with interrupts disabled
#   sw/hi_task_crit16.hex     = hardware-monitor build
#   sw/hi_task_irqcrit16.hex  = interrupt-driven software monitor
sw/hi_task_crit%.hex: sw/hi_task.c sw/mc.h sw/crt0.s sw/link.ld | $(B)
	$(TOOL)-gcc $(CFLAGS) -DCRIT=$* -Wl,--no-warn-rwx-segments -T sw/link.ld -o $(B)/hi_task_crit$*.elf sw/crt0.s $<
	$(TOOL)-objdump -d $(B)/hi_task_crit$*.elf > $(B)/hi_task_crit$*.lst
	$(TOOL)-objcopy -O binary $(B)/hi_task_crit$*.elf $(B)/hi_task_crit$*.bin
	python3 scripts/bin2hex.py $(B)/hi_task_crit$*.bin $@ > /dev/null

sw/hi_task_irqcrit%.hex: sw/hi_task.c sw/mc.h sw/crt0.s sw/link.ld | $(B)
	$(TOOL)-gcc $(CFLAGS) -DSW_IRQ -DCRIT=$* -Wl,--no-warn-rwx-segments -T sw/link.ld -o $(B)/hi_task_irqcrit$*.elf sw/crt0.s $<
	$(TOOL)-objdump -d $(B)/hi_task_irqcrit$*.elf > $(B)/hi_task_irqcrit$*.lst
	$(TOOL)-objcopy -O binary $(B)/hi_task_irqcrit$*.elf $(B)/hi_task_irqcrit$*.bin
	python3 scripts/bin2hex.py $(B)/hi_task_irqcrit$*.bin $@ > /dev/null

# ---------------- arbiter unit test ----------------
$(B)/tb_arbiter.out: tb/tb_arbiter.v rtl/mc_arbiter.v rtl/shared_mem.v | $(B)
	iverilog -g2012 -o $@ $^

test-arb: $(B)/tb_arbiter.out
	vvp -n $<

# crossbar unit test (rtl/mc_xbar.v): 1, 2 and 4 banks
$(B)/tb_xbar_nb%.out: tb/tb_xbar.v rtl/mc_xbar.v rtl/mc_arbiter.v rtl/shared_mem.v | $(B)
	iverilog -g2012 -P tb_xbar.NB=$* -o $@ $^

test-xbar: $(B)/tb_xbar_nb1.out $(B)/tb_xbar_nb2.out $(B)/tb_xbar_nb4.out
	for f in $^; do vvp -n $$f | grep -v finish; done

# ---------------- full system ----------------
# one binary per LAT value (LAT is a Verilog parameter). NO_LA2: without the predictor LA2 (LAPRED=1),
# ten times faster in Icarus; the Verilator models below have it
$(B)/tb_mc_soc_lat%.out: tb/tb_mc_soc.v $(RTL) | $(B)
	iverilog -g2012 -DNO_LA2 -P tb_mc_soc.LAT=$* -o $@ tb/tb_mc_soc.v $(RTL)

SIMARGS = +HEX=sw/hi_task.hex +POLICY=$(POLICY) +PERIOD=$(PERIOD) +BUDGET=$(BUDGET) \
          +GAP=$(GAP) +LO=$(LO) +MODE=$(MODE) +CLO=$(CLO) +BMCFG=$(BMCFG)

sim: $(B)/tb_mc_soc_lat$(LAT).out sw/hi_task.hex
	vvp -n $< $(SIMARGS)

alone: LO = 0
alone: $(B)/tb_mc_soc_lat$(LAT).out sw/hi_task.hex
	vvp -n $< $(SIMARGS)

wave: $(B)/tb_mc_soc_lat$(LAT).out sw/hi_task.hex
	vvp -n $< $(SIMARGS) +VCD
	gtkwave $(B)/mc_soc.vcd

# interrupt tests: timer/software/external, masking, priority, vectored mode,
# and a torture run with the three LO hogs on the bus
test-irq: $(B)/tb_mc_soc_lat$(LAT).out sw/irq_test.hex
	vvp -n $< +HEX=sw/irq_test.hex +POLICY=0 +LO=14 | grep -v readmemh

sweep: $(B)/tb_mc_soc_lat$(LAT).out sw/hi_task.hex
	mkdir -p results && python3 scripts/sweep.py $< results/sweep.csv

# every experiment -> results/*.csv, then the HTML report with the figures
CRITK      = 1 2 4 8 16 32 64 128
SWVARIANTS = $(foreach k,1 2 4 8 16 32,sw/hi_task_sw$(k).hex) sw/hi_task_irq.hex \
             $(foreach k,$(CRITK),sw/hi_task_crit$(k).hex sw/hi_task_irqcrit$(k).hex)
results: $(B)/tb_mc_soc_lat$(LAT).out $(B)/tb_mc_soc_lat2.out $(B)/tb_mc_soc_lat8.out sw/hi_task.hex $(SWVARIANTS)
	mkdir -p results && python3 scripts/experiments.py $<

report:
	python3 scripts/report.py results results/report.html

# our bound vs the Yao/SCE analysis (Agrawal form) and the mode-switch terms
compare:
	python3 scripts/compare_bounds.py results

# ---------------- checks / numbers ----------------
lint:
	verilator --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-DECLFILENAME -Wno-WIDTHEXPAND -Wno-PINCONNECTEMPTY \
	    --top-module mc_soc $(RTL)

synth: | $(B)
	yosys -q -p "read_verilog -sv rtl/mc_arbiter.v; synth -top mc_arbiter; \
	    tee -o $(B)/synth_arbiter.txt stat"
	@grep -E "Number of cells|Chip area" $(B)/synth_arbiter.txt || tail -5 $(B)/synth_arbiter.txt

clean:
	rm -rf $(B) sw/*.hex

.PHONY: vsim-irq test-xbar vsim-compare vsim-ibex ibex-cost vsim tacle tacle-mech la-check all test-arb test-irq sim alone wave sweep results report compare lint synth clean
.PRECIOUS: sw/%.hex

# ---------------- Verilator model (same testbench, ~70x faster than Icarus) ----------------
VL_FLAGS = --binary -j 0 -O3 -Wno-fatal -Wno-lint -Wno-style --top-module tb_mc_soc
$(B)/vl/lat%/tb: tb/tb_mc_soc.v $(RTL)
	mkdir -p $(B)/vl/lat$*
	verilator $(VL_FLAGS) -GLAT=$* -Mdir $(B)/vl/lat$* -o tb tb/tb_mc_soc.v $(RTL) > /dev/null
vsim: $(B)/vl/lat$(LAT)/tb
# FPGA build of the single-cycle SoC (rtl/fpga), driven over APB by tb/tb_fpga.v
RTL_FPGA = $(RTL) rtl/fpga/fpga_local_mem.v rtl/fpga/fpga_shared_mem.v rtl/fpga/mc_meas.v rtl/fpga/mc_fpga_top.v
$(B)/vl_fpga/lat%/tb: tb/tb_fpga.v $(RTL_FPGA)
	mkdir -p $(B)/vl_fpga/lat$*
	verilator $(VL_FLAGS) --top-module tb_fpga +define+FPGA -GLAT=$* -Mdir $(B)/vl_fpga/lat$* -o tb tb/tb_fpga.v $(RTL_FPGA) > $(B)/vl_fpga/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga/lat$*.log | head -30; false)
# the same with both table entries read at the positive edge (fpga/libero/run.sh, STFULL=1)
$(B)/vl_fpga_stfull/lat%/tb: tb/tb_fpga.v $(RTL_FPGA)
	mkdir -p $(B)/vl_fpga_stfull/lat$*
	verilator $(VL_FLAGS) --top-module tb_fpga +define+FPGA +define+ST_FULL -GLAT=$* -Mdir $(B)/vl_fpga_stfull/lat$* -o tb tb/tb_fpga.v $(RTL_FPGA) > $(B)/vl_fpga_stfull/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga_stfull/lat$*.log | head -30; false)

# the Icicle build: mc_fpga_top behind the APB clock-domain crossing (tb_fpga +define+CDC)
$(B)/vl_fpga_cdc/lat%/tb: tb/tb_fpga.v $(RTL_FPGA) rtl/fpga/mc_apb_cdc.v
	mkdir -p $(B)/vl_fpga_cdc/lat$*
	verilator $(VL_FLAGS) --top-module tb_fpga +define+FPGA +define+CDC -GLAT=$* -Mdir $(B)/vl_fpga_cdc/lat$* -o tb tb/tb_fpga.v $(RTL_FPGA) rtl/fpga/mc_apb_cdc.v > $(B)/vl_fpga_cdc/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga_cdc/lat$*.log | head -30; false)

# ---------------- the same SoC with lowRISC Ibex as the HI core (third_party/ibex, v2.1.0) ----------------
# clone: git clone --depth 1 --branch v2.1.0 https://github.com/lowRISC/ibex.git third_party/ibex
IBEX   = third_party/ibex
IBEXP  = $(IBEX)/vendor/lowrisc_ip/ip
IBEXC  = $(IBEX)/dv/uvm/core_ibex/common/prim
IBEX_PKGS = $(IBEXC)/prim_pkg.sv $(IBEXP)/prim/rtl/prim_ram_1p_pkg.sv $(IBEXP)/prim/rtl/prim_secded_pkg.sv \
            $(IBEXP)/prim/rtl/prim_util_pkg.sv $(IBEXP)/prim/rtl/prim_mubi_pkg.sv \
            $(IBEXP)/prim/rtl/prim_count_pkg.sv $(IBEXP)/prim/rtl/prim_cipher_pkg.sv $(IBEX)/rtl/ibex_pkg.sv
IBEX_FLAGS = +define+IBEX_CORE +define+RVFI -I$(IBEXP)/prim/rtl -I$(IBEX)/vendor/lowrisc_ip/dv/sv/dv_utils \
             -y $(IBEX)/rtl -y $(IBEXC) -y $(IBEXP)/prim/rtl -y $(IBEXP)/prim_generic/rtl -Wno-MULTIDRIVEN
RTL_IBEX = $(filter-out $(CORE),$(RTL)) rtl/ibex_hi_core.sv
# simulators of the side-by-side comparison (scripts/compare_run.py, irq_la.py, la_fuzz.py): without LA2;
# master 1 a traffic generator (vl_l, vl_li) or an LO core (vl_lc, vl_lci: Ibex as the HI core)
$(B)/vl_l/lat%/tb: tb/tb_mc_soc.v $(RTL)
	mkdir -p $(B)/vl_l/lat$*
	verilator $(VL_FLAGS) +define+NO_LA2 -GLAT=$* -Mdir $(B)/vl_l/lat$* -o tb tb/tb_mc_soc.v $(RTL) > /dev/null
$(B)/vl_lc/lat%/tb: tb/tb_mc_soc.v $(RTL)
	mkdir -p $(B)/vl_lc/lat$*
	verilator $(VL_FLAGS) +define+NO_LA2 -GLAT=$* -GLO_CORE=1 -Mdir $(B)/vl_lc/lat$* -o tb tb/tb_mc_soc.v $(RTL) > /dev/null
$(B)/vl_li/lat%/tb: tb/tb_mc_soc.v $(RTL_IBEX)
	mkdir -p $(B)/vl_li/lat$*
	verilator $(VL_FLAGS) +define+NO_LA2 $(IBEX_FLAGS) -GLAT=$* -Mdir $(B)/vl_li/lat$* -o tb $(IBEX_PKGS) tb/tb_mc_soc.v $(RTL_IBEX) > $(B)/vl_li/lat$*.log 2>&1 || (tail -30 $(B)/vl_li/lat$*.log; false)
$(B)/vl_lci/lat%/tb: tb/tb_mc_soc.v $(RTL) rtl/ibex_hi_core.sv
	mkdir -p $(B)/vl_lci/lat$*
	verilator $(VL_FLAGS) +define+NO_LA2 $(IBEX_FLAGS) -GLAT=$* -GLO_CORE=1 -Mdir $(B)/vl_lci/lat$* -o tb $(IBEX_PKGS) tb/tb_mc_soc.v $(RTL) rtl/ibex_hi_core.sv > $(B)/vl_lci/lat$*.log 2>&1 || (tail -30 $(B)/vl_lci/lat$*.log; false)
vsim-compare: $(foreach v,l lc li lci,$(foreach l,4 8 16,$(B)/vl_$(v)/lat$(l)/tb))
# the interrupt runs use their own copy of the single-cycle model (tacle_run.py irq,
# la_irq_mutants.py)
$(B)/vl_irq/lat%/tb: tb/tb_mc_soc.v $(RTL)
	mkdir -p $(B)/vl_irq/lat$*
	verilator $(VL_FLAGS) -GLAT=$* -Mdir $(B)/vl_irq/lat$* -o tb tb/tb_mc_soc.v $(RTL) > /dev/null
vsim-irq: $(B)/vl_irq/lat$(LAT)/tb
$(B)/vl_ibex/lat%/tb: tb/tb_mc_soc.v $(RTL_IBEX)
	mkdir -p $(B)/vl_ibex/lat$*
	verilator $(VL_FLAGS) $(IBEX_FLAGS) -GLAT=$* -Mdir $(B)/vl_ibex/lat$* -o tb $(IBEX_PKGS) tb/tb_mc_soc.v $(RTL_IBEX) > $(B)/vl_ibex/lat$*.log 2>&1 || (tail -30 $(B)/vl_ibex/lat$*.log; false)
vsim-ibex: $(B)/vl_ibex/lat$(LAT)/tb
# FPGA build with Ibex (rtl/fpga + the Ibex wrapper; Ibex's clock gate as a wire)
# and ibex_core.sv with two edits in its RVFI tracer for Synplify (scripts/ibex_fpga_patch.py)
RTL_FPGA_IBEX = $(filter-out $(CORE),$(RTL_FPGA)) rtl/ibex_hi_core.sv rtl/fpga/prim_clock_gating.sv $(B)/ibex_fpga/ibex_core.sv
$(B)/ibex_fpga/ibex_core.sv: $(IBEX)/rtl/ibex_core.sv scripts/ibex_fpga_patch.py
	mkdir -p $(B)/ibex_fpga
	python3 scripts/ibex_fpga_patch.py $< $@
$(B)/vl_fpga_ibex/lat%/tb: tb/tb_fpga.v $(RTL_FPGA_IBEX)
	mkdir -p $(B)/vl_fpga_ibex/lat$*
	verilator $(VL_FLAGS) $(IBEX_FLAGS) --top-module tb_fpga +define+FPGA -GLAT=$* -Mdir $(B)/vl_fpga_ibex/lat$* -o tb $(IBEX_PKGS) tb/tb_fpga.v $(RTL_FPGA_IBEX) > $(B)/vl_fpga_ibex/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga_ibex/lat$*.log | head -30; false)
# the same with both table entries read at the positive edge (fpga/libero/run.sh, STFULL=1)
$(B)/vl_fpga_ibex_stfull/lat%/tb: tb/tb_fpga.v $(RTL_FPGA_IBEX)
	mkdir -p $(B)/vl_fpga_ibex_stfull/lat$*
	verilator $(VL_FLAGS) $(IBEX_FLAGS) --top-module tb_fpga +define+FPGA +define+ST_FULL -GLAT=$* -Mdir $(B)/vl_fpga_ibex_stfull/lat$* -o tb $(IBEX_PKGS) tb/tb_fpga.v $(RTL_FPGA_IBEX) > $(B)/vl_fpga_ibex_stfull/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga_ibex_stfull/lat$*.log | head -30; false)
$(B)/vl_fpga_ibex_cdc/lat%/tb: tb/tb_fpga.v $(RTL_FPGA_IBEX) rtl/fpga/mc_apb_cdc.v
	mkdir -p $(B)/vl_fpga_ibex_cdc/lat$*
	verilator $(VL_FLAGS) $(IBEX_FLAGS) --top-module tb_fpga +define+FPGA +define+CDC -GLAT=$* -Mdir $(B)/vl_fpga_ibex_cdc/lat$* -o tb $(IBEX_PKGS) tb/tb_fpga.v $(RTL_FPGA_IBEX) rtl/fpga/mc_apb_cdc.v > $(B)/vl_fpga_ibex_cdc/lat$*.log 2>&1 || (grep -E "%Error" $(B)/vl_fpga_ibex_cdc/lat$*.log | head -30; false)
# logic cost of both cores and LA-ST(+irq) on Ibex (needs sv2v: SV2V=path)
ibex-cost:
	python3 scripts/ibex_cost.py

# ---------------- TACLeBench (clone https://github.com/RTSYork/tacle-bench next to this repo) ----------------
TACLE ?= ../tacle-bench
tacle: $(B)/vl/lat$(LAT)/tb
	python3 scripts/tacle_build.py $(TACLE)
	python3 scripts/tacle_run.py alone
tacle-mech:
	python3 scripts/tacle_run.py mech
# lookahead predictor cost (yosys) and fault-injection check
la-check: $(B)/vl/lat4/tb
	python3 scripts/la_cost.py
	python3 scripts/la_mutants.py

# Libero: standalone synthesis, place & route and timing of mc_fpga_top
print-rtl:
	@echo $(RTL)
print-rtl-fpga:
	@echo $(RTL_FPGA)
CLK_NS ?= 26.0
libero:
	fpga/libero/run.sh $(CLK_NS)
libero-ibex: $(B)/vl_fpga_ibex/lat4/tb
	IBEX=1 fpga/libero/run.sh $(CLK_NS)
.PHONY: print-rtl print-rtl-fpga libero libero-ibex
