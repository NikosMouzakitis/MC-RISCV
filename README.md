# MC-RISCV: request lookahead for mixed-criticality RISC-V

A mixed-criticality RISC-V system-on-chip in Verilog. One high-criticality (HI)
core shares an on-chip SRAM with low-criticality (LO) bus masters (three traffic
generators, or a second core running a real program) through a criticality-aware
arbiter and a hardware budget monitor.

**Request lookahead** lets the arbiter grant an LO access only when the HI core
provably makes no shared-memory request while that access occupies the memory.
Such a grant cannot delay the HI core by a single cycle. With lookahead as the only
protection, enforced from reset on (inside the HI jobs and between them), every HI
job and the whole run take exactly as many cycles as without any LO traffic; the
scripts below check this run by run. The HI core is not
modified: a small unit beside it reads the PC, the interrupt enable, the register
writes and, for the side-table predictor (LA-ST), one entry of a table that
`scripts/side_table.py` builds from the linked ELF file.

The same RTL runs:

- with two HI cores: a single-cycle RV32IM core (`rtl/core`) or lowRISC Ibex
  v2.1.0 (`rtl/ibex_hi_core.sv`, submodule `third_party/ibex`);
- bare metal, with a periodic timer interrupt, or under FreeRTOS
  (submodule `third_party/FreeRTOS-Kernel`);
- in Verilator / Icarus simulation, and on a Microchip PolarFire SoC FPGA
  (Icicle kit) with results cycle-identical to the simulation.

## Repository layout

```
rtl/                 the SoC
  mc_soc.v             top level (HI core, arbiter, monitor, lookahead, memories, LO masters)
  mc_arbiter.v         criticality-aware arbiter: round robin / fixed priority / MC mode
  budget_monitor.v     HI job budget: C_LO mode switch, interference credit, lookahead grants
  mc_xbar.v            connects masters, arbiter and shared memory (one bank here)
  lookahead.v          LA1: straight-line window
  lookahead2.v         LA2: all paths of the window, safe local pointers
  lookahead_st.v       LA-ST(+irq): link-time side table check
  core/                single-cycle RV32IM + Zicsr core
  ibex_hi_core.sv      Ibex as the HI core (wrapper)
  fpga/                FPGA build: block RAMs, measurement unit, APB loader, clock crossing
  aip.v                access interval prediction, a baseline (not safe: it guesses)
  lo_core_sys.v        a second RV32IM core as an LO master
  mc_regs.v clint.v core_port.v shared_mem.v traffic_gen.v
tb/                  testbenches: arbiter and crossbar unit tests, full SoC, FPGA top over APB
formal/              what is proved of the arbiter, the monitor and the memory (single_la.v) and of the lookahead unit (la_st_props.vh)
sw/                  HI programs: startup, linker scripts, MMIO helpers (mc.h)
  tacle/               wrapper that runs a TACLeBench program as periodic HI jobs
  locore/              wrapper that runs a TACLeBench program for ever on the LO core
  freertos/            FreeRTOS port glue, config, TACLeBench as a FreeRTOS task
scripts/             build, run and check scripts (Python 3, standard library only)
syn/                 Ibex synthesis top for the logic-cost script
fpga/                Libero (standalone and Icicle kit) build scripts, board host program
third_party/         submodules: lowRISC Ibex v2.1.0, FreeRTOS-Kernel V11.3.3
```

## Requirements

Tested on Ubuntu 24.04 with:

| Tool | Version | Needed for |
|---|---|---|
| Verilator | 5.020 | all TACLeBench, Ibex, FreeRTOS and FPGA-model runs |
| RISC-V GCC (`riscv64-unknown-elf-*`) | 13.2.0 | compiling the HI programs (`-march=rv32im_zicsr -mabi=ilp32`) |
| Python | 3.12 | scripts (standard library only) |
| Icarus Verilog | 12.0 | the quick tests (`make test-arb`, `make sim`, ...) |
| Yosys | 0.33 | the proofs (`scripts/formal_single.sh`, `scripts/formal_la_st.py`) and logic cost (`make synth`, `scripts/la_cost.py`, `scripts/ibex_cost.py`) |
| sv2v | any recent | only `scripts/ibex_cost.py` and the Ibex part of `scripts/formal_la_st.py` (`SV2V=/path/to/sv2v`) |
| GTKWave | any | only `make wave` |
| Microchip Libero SoC | 2026.1 | only the FPGA builds |

On Ubuntu: `sudo apt install verilator iverilog yosys gcc-riscv64-unknown-elf gtkwave`.

## Getting the sources

```bash
git clone --recurse-submodules <this repository> MC-RISCV
cd MC-RISCV

# TACLeBench, next to this repository (the scripts default to ../tacle-bench)
git clone https://github.com/RTSYork/tacle-bench.git ../tacle-bench
git -C ../tacle-bench checkout 4e4fbf7710e5d6a089f0bba86c8f425b9c71bf7e
```

If you cloned without `--recurse-submodules`: `git submodule update --init`.
If TACLeBench is elsewhere, set `TACLE=/path/to/tacle-bench` (used by the FreeRTOS
and interrupt-sweep scripts) and pass the same path to `scripts/tacle_build.py`.
Every command below runs from the repository root. Build outputs go to `build/`,
program images to `sw/**/hex/`, result tables to `results/`.

## Quick start (Icarus, a few minutes)

```bash
make test-arb        # arbiter unit test: random traffic, rule checks -> PASS
make test-xbar       # the same rules with 1, 2 and 4 memory banks -> PASS
make test-irq        # interrupt tests of the single-cycle core -> ALL IRQ TESTS PASSED
make alone           # the demo HI task (sw/hi_task.c) without LO traffic: isolation timing
make sim POLICY=0    # the same against three LO masters, round robin
make sim POLICY=2 BUDGET=1 PERIOD=100      # MC regulation
make sim POLICY=2 CLO=3600 BMCFG=3         # hardware C_LO mode switch
make sweep           # every policy and setting -> results/sweep.csv
make wave POLICY=2   # waveforms in GTKWave
make lint            # Verilator lint of the SoC
```

`make sim` passes the options `POLICY`, `PERIOD`, `BUDGET`, `GAP`, `LO`, `MODE`, `CLO`
and `BMCFG` to the testbench; the others are plusargs of a simulator (`+NAME=value`). The full list, with
defaults, is at the top of `tb/tb_mc_soc.v`; the main ones:

| Option | Meaning |
|---|---|
| `HEX` | program image of the HI core |
| `POLICY` | 0 round robin, 1 fixed priority, 2 MC (regulation + modes, round robin among the allowed), 3 MC with fixed priority |
| `PERIOD`, `BUDGET` | MC regulation: grants per period for each LO master |
| `LO`, `GAP` | enabled LO masters (bit mask), idle cycles between their accesses |
| `CLO`, `BMCFG` | budget monitor: C_LO, and a sum of 1 HW switch, 2 auto return, 4 credit, 8 lookahead |
| `CREDIT` | interference credit in cycles (BMCFG value 4 set) |
| `LAPRED` | lookahead predictor: 0 LA1, 1 LA2 (only in `build/vl`, `vl_irq`, `vl_ibex`), 2 LA-ST (needs `STAB`), 3 LA-ST+irq (needs `STAB`) |
| `STAB` | side table image from `scripts/side_table.py` |
| `LAOUT` | enforce the lookahead between the jobs too, from reset on |
| `AIP`, `AIPM`, `PRED` | access interval prediction instead of the lookahead: mode, margin, idle timeout |
| `AIPCR` | with `AIP` and a `CREDIT`: 1 prediction only while credit is left, 2 the same plus lookahead grants, which need no credit |
| `LOHEX` | program of the LO core (models with an LO core) |
| `COMMIT`, `PCTRACE`, `TRACE` | instruction, per-cycle and bus traces |

Lookahead as the only protection is `+POLICY=2 +BUDGET=0 +PERIOD=0 +BMCFG=12 +CREDIT=0
+LAOUT` with `+LAPRED` and `+STAB`. Without `+LAOUT` it is enforced only inside the HI
jobs; an LO access already in the memory when a job starts can then delay that job by
up to L - 1 cycles.

Every run ends with one `RESULT key=value ...` line, which the scripts parse. In it,
`job_max` is the longest HI job, `stall_max` the most cycles a job waited, `lo_job` the
LO accesses served inside the jobs, `unsound` the cycles in which a predictor said
"quiet" and a HI request followed within L cycles (0 for every lookahead), and `crc` a
CRC-32 over all retired instructions.

## Simulation models (Verilator)

```bash
make vsim LAT=4          # single-cycle core          -> build/vl/lat4/tb
make vsim-irq LAT=4      # the same, used by the interrupt runs -> build/vl_irq/lat4/tb
make vsim-ibex LAT=4     # Ibex as the HI core        -> build/vl_ibex/lat4/tb
make vsim-compare        # all models of step 3, L = 4, 8, 16, without LA2:
                         #   build/vl_l, vl_li (Ibex): three traffic generators
                         #   build/vl_lc, vl_lci (Ibex): one LO core with a program
```

`LAT` is the shared-memory latency L in cycles (the lookahead window is W = L).
A single model of the last group: `make build/vl_l/lat4/tb`.

## TACLeBench experiments

The scripts run the programs in parallel and write one CSV per experiment to
`results/`. `tacle_build.py`, `tacle_run.py`, `compare_run.py`, `irq_la.py`,
`ibex_check.py`, `rtos_run.py`, `rtos_prot.py` and `fpga_check.py` accept program names to run a subset, for
example `python3 scripts/tacle_run.py alone bsort fac`; the others take the
programs that passed in `results/tacle_alone.csv`. With program names most scripts
write to a file of their own (`..._partial.csv` or `..._part.csv`), so the table of
all programs stays. The order below matters, because later steps read the CSVs of
earlier ones: always run `tacle_run.py alone` without names once.

Run time: to try the whole flow quickly, build only a few short programs in step 1, e.g.
`python3 scripts/tacle_build.py ../tacle-bench recursion fac adpcm_dec ndes huff_enc sha
md5 bitcount` (also for the two timer builds), and leave out the names in all later
steps: they then run on what was built. These eight are the ones that `la_mutants.py`
needs. All 54 programs with every option take many hours on a 16-thread
workstation. The number of parallel runs is `JOBS` for `compare_run.py`, `irq_la.py`,
`la_fuzz.py` and `fpga_check.py`, and `RTOS_JOBS` for `rtos_run.py`. For long runs,
`python3 scripts/guard.py <command>` (Linux with systemd and cgroup v2) limits processors
and memory and pauses the command while the processor is too hot; its settings are at
the top of the file.

### 1. Build the programs

```bash
python3 scripts/tacle_build.py ../tacle-bench                     # bare metal
TACLE_TICK=10000 python3 scripts/tacle_build.py ../tacle-bench    # timer tick every 10^4 cycles (<name>_tick)
TACLE_TICK=10000 TACLE_TICK_VEC=1 python3 scripts/tacle_build.py ../tacle-bench   # the same for Ibex (vectored mtvec, <name>_tickv)
```

Each program's `main` runs as one HI job, twice, after its self-check. The
scripts print which programs build and fit in the local RAM.

Two programs are built but not run: `susan` (its local arrays overflow the stack in the
local RAM) and `ammunition` (too long to simulate). The self-check of `fft` (a negative
float converted to an unsigned integer, undefined in C) and of `cjpeg_transupp` depends on
the platform; for these two the scripts accept a failed self-check, and the core was
compared with `scripts/iss.py` instruction by instruction.

### 2. Single-cycle core: correctness, isolation times, interrupts

```bash
make vsim LAT=4 && make vsim-irq LAT=4
python3 scripts/tacle_run.py alone    # correctness, C0, quiet cycles vs oracle -> results/tacle_alone.csv
python3 scripts/tacle_run.py mech     # RR, LA1, LA2, AMC, credit at 5% slack   -> results/tacle_mech.csv
python3 scripts/tacle_run.py st       # side tables (LA-ST), adds its columns to both CSVs
python3 scripts/tacle_run.py irq      # timer interrupt on, LA-ST+irq           -> results/tacle_irq.csv
sh scripts/irq_sweep.sh               # tick period x handler weight            -> results/tacle_irq_t*.csv
python3 scripts/unsound_check.py      # cycle-level soundness monitor, every predictor -> results/unsound_check.csv
python3 scripts/st_check.py           # side-table size and instruction-level replay   -> results/st_check.csv
python3 scripts/jump_tables.py        # jumps through a register stay in their function -> results/jump_tables.csv
```

The analysis assumes that a jump through a register which is not a return, as compilers use it for `switch`,
stays in its function. `jump_tables.py` reads the jump table of every such jump and checks each entry. It
needs only the programs of step 1. In the 54 programs it finds 23 such jumps, in 17 programs, and no
indirect call; all entries stay in their function.

L = 8: `make vsim LAT=8 && make vsim-irq LAT=8`, then the phases of `tacle_run.py` with
`TACLE_LAT=8` (outputs end in `_lat8.csv`).

In these runs lookahead is enforced only inside the jobs. The runs with lookahead at all
times are the ones of steps 3, 4 and 6.

### 3. All protections side by side

Every program under round robin, fixed priority, access interval prediction (AIP),
lookahead alone (LA1, LA-ST), the interference credit and the C_LO switch, the last two
also with LA-ST:

```bash
make vsim-compare
for core in sc ibex; do
  # three traffic generators, L = 4, slacks of 2, 5, 10 and 20% -> results/pol_<core>_L4.csv
  SLACKS="2 5 10 20" python3 scripts/compare_run.py pol $core 4
  # slower memories, 5% slack -> results/pol_<core>_L8.csv, ..._L16.csv
  python3 scripts/compare_run.py pol $core 8
  python3 scripts/compare_run.py pol $core 16
  # prediction under the same credit, without and with lookahead -> results/pol_<core>_L4_aipcr.csv
  CFGS="aipcr aipcr_la" SLACKS="2 5 10" SUFFIX=_aipcr python3 scripts/compare_run.py pol $core 4
done
# real LO programs instead of the generators -> results/lo_<core>_L4.csv
python3 scripts/lo_build.py ../tacle-bench adpcm_enc sha ndes fir2dim
python3 scripts/compare_run.py lo sc 4
python3 scripts/compare_run.py lo ibex 4
```

Each run is checked: the program's own result, the bound of its protection, and for
lookahead alone the same cycles as in isolation, job by job and for the whole run. The
runs with L = 8 and 16 and those with an LO core leave out the two longest programs, `test3` and
`pm`. The last line is `CHECK OK` or `CHECK FAIL`. `KEEP=1` stores finished runs, so that an
interrupted command goes on where it stopped. The columns are explained at the top of
the script. AIP may delay a job (that is its result, not a failure).

### 4. Lookahead alone with interrupts, and random programs

```bash
python3 scripts/irq_la.py                       # every interrupt build of steps 1, 2 and 5 -> results/irq_la.csv
python3 scripts/la_fuzz.py sc 4 500 1000        # 500 random programs, seeds from 1000      -> results/fuzz.csv
python3 scripts/la_fuzz.py sc 8 500 2000        # 2000 different programs in all
python3 scripts/la_fuzz.py ibex 4 500 3000
python3 scripts/la_fuzz.py ibex 8 500 4000
AIPCR=1 python3 scripts/la_fuzz.py sc 4 300 7000   # also prediction under the credit        -> results/fuzz_acr.csv
AIPCR=1 python3 scripts/la_fuzz.py ibex 4 300 7000
for core in sc ibex; do
  MUT=short python3 scripts/la_fuzz.py $core 4 30    # side tables one instruction too short: must be found
  MUT=handler python3 scripts/la_fuzz.py $core 4 30  # every handler called quiet: must be found
done
```

`irq_la.py` runs the builds it finds, and needs `build/vl_l` and `build/vl_li` for L = 4 and
8. With `MUT`, `BAD` lines are expected and `CHECK OK` means that the wrong tables were
found; use 30 programs or more, since a wrong table does not show in every program.

More fault injection, in the predictors themselves:

```bash
make vsim LAT=4 && make vsim-irq LAT=8
python3 scripts/la_mutants.py         # LA2 with a too-short window / no base check -> results/la_mutants.csv
sh scripts/irq_mutants_rebuild.sh     # a table that claims a shared handler quiet  -> results/la_irq_mutants.csv
make vsim-ibex LAT=8
IBEX=1 sh scripts/irq_mutants_rebuild.sh   # the same on Ibex -> results/ibex_la_irq_mutants.csv
```

The correct predictors must keep every HI job at exactly its isolated time (`irq_mutants`:
no unsound cycle); the mutants must fail.

### 5. Ibex as the HI core

```bash
make vsim-ibex LAT=4
python3 scripts/ibex_check.py         # every program alone, C0 and accesses vs the single-cycle core,
                                      # and lockstep against scripts/iss.py -> results/ibex_alone.csv
export TACLE_SIM=build/vl_ibex/lat4/tb TACLE_TAG=ibex_
python3 scripts/tacle_run.py alone && python3 scripts/tacle_run.py mech && python3 scripts/tacle_run.py st
python3 scripts/tacle_run.py irq      # uses the <name>_tickv builds
# L = 8, light timer handler (make vsim-ibex LAT=8 first) -> results/ibex_tacle_irq_lat8.csv
TACLE_SIM=build/vl_ibex/lat8/tb TACLE_LAT=8 TACLE_IRQ_FAST=1 TACLE_MAXCYC=4000000000 python3 scripts/tacle_run.py irq
unset TACLE_SIM TACLE_TAG
IBEX=1 sh scripts/irq_sweep.sh
IBEX=1 python3 scripts/la_mutants.py
IBEX=1 python3 scripts/st_check.py
```

### 6. FreeRTOS

```bash
python3 scripts/freertos_build.py sw/freertos/boot.c -o boot      # kernel smoke test
python3 scripts/rtos_run.py                     # each program as the periodic HI task, kernel data local
RTOS_KSHARED=1 python3 scripts/rtos_run.py      # kernel data in shared memory
python3 scripts/rtos_prot.py                    # AMC / credit, with and without lookahead
RTOS_KSHARED=1 python3 scripts/rtos_prot.py
RTOS_IBEX=1 python3 scripts/rtos_run.py         # the same on Ibex (also with RTOS_KSHARED=1)
RTOS_IBEX=1 python3 scripts/rtos_prot.py
```

`rtos_run.py` needs `results/tacle_irq.csv` (Ibex: `results/ibex_tacle_irq.csv`). It builds
the FreeRTOS images itself and checks that, with lookahead alone, every HI job and the
whole run, kernel and ticks included, take exactly as long as without LO traffic. With
program names it writes `results/rtos_tacle_partial.csv` (`..._K_partial.csv` with
`RTOS_KSHARED=1`, `ibex_...` with `RTOS_IBEX=1`); give that file to `rtos_prot.py` with
`RTOS_SRC=<csv>`.
One result is not usable: `huff_dec` on the single-cycle core with `RTOS_KSHARED=1` (`ok` = 0, left out
by the later steps). Run a second time, this benchmark reads stack memory that it never wrote, so its
work depends on where interrupts left their data, and under round robin it does not end: the run stops at the limit of 3 x 10^9 cycles, after a long time.
`KEEP=<file>` stores every finished run of both scripts, so that an interrupted command
goes on where it stopped.

### 7. Proofs

```bash
scripts/formal_single.sh              # arbiter, monitor: L = 2, 4, 8, 16 -> results/formal_single.txt
python3 scripts/formal_la_st.py     # lookahead unit: both cores, L = 2, 4, 8, 16 -> results/formal_la_st.txt
python3 scripts/formal_la_st.py sc 4   # only one core and one L
```

The first script proves by k-induction with Yosys, on the arbiter, the budget monitor and the memory of this
repository and for any requests, that (0) with lookahead alone the HI core gets every
grant and answer in the same cycle as without LO masters, (1) with a credit X it waits
at most max(X - 1, L - 1) cycles in a job, and (2) after the C_LO switch at most L - 1.
The assumption is the lookahead contract: "quiet" in cycle t means no HI request in
t .. t + L - 1. The simulations check that assumption in every cycle. Each broken variant
(`MUT_...`, `COVER`) must be refuted.

The second script proves that the RTL of LA-ST and LA-ST+irq computes this "quiet" as defined, in
every cycle, for any program and any table, with the complete core (its own or Ibex; only the results
of multiplications and divisions are free): the safe bits agree with the values in the registers, the
table words are those of the PC and of the handler address, and "quiet" is 1 exactly if the check of
these words succeeds. It covers the simulated design and both FPGA versions. `formal/la_st_props.vh`
states the properties and the assumptions. Ten broken variants must be refuted. The analysis tool
(`scripts/side_table.py`) and the behaviour of the cores are not covered by these proofs.

### 8. Logic cost

```bash
python3 scripts/la_cost.py                       # predictors (Yosys, 6-input LUTs) -> results/la_cost.csv
SV2V=/path/to/sv2v python3 scripts/ibex_cost.py  # both cores and LA-ST(+irq) on Ibex -> results/ibex_cost.csv
python3 scripts/la_unit_cost.py                  # the complete lookahead units, with the logic that keeps the safe bits
                                                 # (syn/la_unit_cost.v) -> results/la_unit_cost.csv
make synth                                       # arbiter area
```

## Reference simulator and traces

`scripts/iss.py` is a small RV32IM instruction-set simulator. Run the SoC with
`+COMMIT=trace.txt` and compare:

```bash
build/vl/lat4/tb +HEX=sw/tacle/hex/bsort.hex +LO=0 +COMMIT=/tmp/bsort.commit
python3 scripts/iss.py sw/tacle/hex/bsort.hex /tmp/bsort.commit
```

`scripts/side_table.py <elf> <hex> <out> [W] --trace <commit>` replays a trace
against a side table and fails if any instruction is called quiet while a shared
access follows within W instructions.

## FPGA (Microchip PolarFire SoC, Icicle kit)

The FPGA build (`rtl/fpga`) replaces the memories with block RAMs read on the
clock edges that reproduce the simulated timing, and adds a measurement unit
that counts the testbench's quantities and a CRC-32 over every retired
instruction. LA1 and LA2 are left out (they need more RAM read ports).

1. **The FPGA RTL in simulation**, compared run by run with the simulation model:

   ```bash
   make build/vl_fpga/lat4/tb build/vl_fpga_ibex/lat4/tb
   python3 scripts/fpga_check.py            # single-cycle core -> results/fpga_check.csv
   python3 scripts/fpga_check.py --ibex     # Ibex              -> results/fpga_check_ibex.csv
   python3 scripts/fpga_crc_trace.py        # the CRC against scripts/iss.py
   python3 scripts/fpga_check.py --alone --out results/fpga_alone_sc.csv            # zero delay, also with --ibex
   ```

   By default the programs with C0 up to 10^7 cycles run; `--limit 1000000000` takes all 54.

   `--alone` runs each program without LO traffic and with lookahead alone at all times; on
   the FPGA build both must take the same cycles with the same CRC.

   `fpga_check.py` needs the bare-metal, interrupt and FreeRTOS images, their side
   tables (`tacle_run.py st` and `irq`, `rtos_run.py`) and the CSVs of the steps above (it picks the programs and configurations from them).

2. **Standalone synthesis, place and route** (Libero in batch mode; resources and
   timing): `make libero` or `make libero-ibex`. Set `LIBERO` to the `libero`
   binary and `LM_LICENSE_FILE` to your license server. `NOLA=1` builds the
   platform without the lookahead unit and its table, to compare the clock.
   `STFULL=1` reads both table entries on the rising clock edge, so that the check of
   the lookahead has the whole cycle; `scripts/fpga_fmax.py` collects the
   clocks of six builds with a target of 50 MHz (20 ns) -> `results/fpga_fmax.csv`:

   ```bash
   for i in 0 1; do                               # 0: single-cycle core, 1: Ibex
     IBEX=$i NOLA=0 BUILD=build/fmax/i${i}_n0 fpga/libero/run.sh 20.0      # first version
     IBEX=$i NOLA=1 BUILD=build/fmax/i${i}_n1 fpga/libero/run.sh 20.0      # without lookahead
     IBEX=$i STFULL=1 BUILD=build/fmax/i${i}_full fpga/libero/run.sh 20.0  # second version
   done
   python3 scripts/fpga_fmax.py
   ```

   The
   simulator of that version is `make build/vl_fpga_stfull/lat4/tb` (Ibex:
   `build/vl_fpga_ibex_stfull/lat4/tb`), for `scripts/fpga_check.py --fpga`.

3. **Icicle kit design**: the SoC as an APB target on FIC3 (0x4100_0000) of the
   kit's reference design, with Linux on the application cores.

   ```bash
   export ICICLE_REF=/path/to/icicle-kit-reference-design   # https://github.com/polarfire-soc/icicle-kit-reference-design, tested at 9c34320
   make build/vl_fpga_cdc/lat4/tb && fpga/icicle/build.sh                    # single-cycle core
   make build/vl_fpga_ibex_cdc/lat4/tb && IBEX=1 fpga/icicle/build.sh        # Ibex
   ```

   `STFULL=1 MC_FREQ=45` builds the version that reads the table on the rising clock
   edge, for 45 MHz (Ibex: 48); check in `mc.log` that the timing constraints are met.
   For Ibex, `VFILES=build/vl_fpga_ibex_stfull/lat4/Vtb_fpga__verFiles.dat` gives its file list.

   The output is a FlashPro Express job (`build/icicle*/job/`) with the fabric
   and sNVM only; the reference design repository is only read. Programming the
   board replaces its fabric design.

4. **On the board**: copy `fpga/host/mc_host.c` to the kit, build it there
   (`gcc -O2 -o mc_host mc_host.c`), and run the same comparison over ssh:

   ```bash
   python3 scripts/fpga_check.py --board root@<board-ip>
   python3 scripts/fpga_check.py --ibex --board root@<board-ip>
   python3 scripts/fpga_check.py --alone --board root@<board-ip> --out results/fpga_alone_board.csv
   ```

   The second version (`STFULL=1`) on the board, against its own simulator, and then the time of
   long runs in seconds, by the clock of Linux, with lookahead alone and without LO load:

   ```bash
   python3 scripts/fpga_check.py --fpga build/vl_fpga_stfull/lat4/tb --out results/fpga_check_stfull.csv
   python3 scripts/fpga_check.py --board root@<board-ip> --out results/fpga_board_stfull.csv
   python3 scripts/fpga_check.py --alone --board root@<board-ip> --out results/fpga_board_alone_stfull.csv
   python3 scripts/fpga_wall.py --board root@<board-ip> --out results/fpga_wall.csv
   ```

   (Ibex: `--ibex`, `build/vl_fpga_ibex_stfull/lat4/tb` and other output names.)

## Third-party code

- `third_party/ibex`: lowRISC Ibex v2.1.0 (Apache-2.0), unmodified. For the FPGA
  build, `scripts/ibex_fpga_patch.py` writes an edited copy of `ibex_core.sv` to
  `build/` (two RVFI trace lines in an equivalent form for Synplify), and
  `rtl/fpga/prim_clock_gating.sv` replaces its clock gate with a wire.
- `third_party/FreeRTOS-Kernel`: FreeRTOS-Kernel V11.3.3 (MIT), unmodified.
- TACLeBench is not included; see "Getting the sources". Its programs carry
  their own licenses.

## License

Copyright 2026 Nikolaos Mouzakitis.

The code in this repository (everything outside `third_party/`) is licensed
under the Apache License, Version 2.0; see `LICENSE`. The submodules keep their
own licenses.
