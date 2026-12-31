#!/usr/bin/env python3
"""formal_la_st.py -- proof on the RTL that the lookahead unit computes the defined condition: formal/la_st_props.vh,
by k-induction with Yosys, for the simulated platform and both FPGA versions with each core, and broken units that must be refuted.
usage: scripts/formal_la_st.py [LAT ...]   (default 2 4 8 16)      output: results/formal_la_st.txt      JOBS=3
The design's own files are used; the copies in build/formal_unit only get outputs for their state. The cores are complete except for
their multipliers, whose results are free. The bus, the memories behind it and the peripherals are free inputs. Ibex is converted with sv2v
(SV2V=path, default build/tools/sv2v/sv2v-Linux/sv2v), as in scripts/ibex_cost.py."""
import concurrent.futures as cf, os, pathlib, re, subprocess, sys
os.chdir(pathlib.Path(__file__).resolve().parent.parent)
B = pathlib.Path("build/formal_unit"); B.mkdir(parents=True, exist_ok=True)
WORDS = 16                                       # words of the local RAM and of the table in the proof
FREE = "mc_xbar budget_monitor mc_regs clint core_port traffic_gen aip muldiv lookahead ibex_multdiv_fast".split()
CORE = "agu alu alu_control branch_unit csr imm_gen lsu muldiv regfile riscv_core".split()

def sub(t, a, b, n=1):
    assert t.count(a) == n, (a, t.count(a)); return t.replace(a, b)
def last_end(t, add): i = t.rindex("endmodule"); return t[:i] + add + "\n" + t[i:]
def read(f): return open(f).read()

F = {f"rtl/core/{c}.v": read(f"rtl/core/{c}.v") for c in CORE}
for f in "mc_soc mc_xbar budget_monitor mc_regs clint core_port traffic_gen aip lookahead lookahead_st".split(): F[f"rtl/{f}.v"] = read(f"rtl/{f}.v")
F["rtl/fpga/fpga_local_mem.v"] = read("rtl/fpga/fpga_local_mem.v")
SV2V = os.environ.get("SV2V", "build/tools/sv2v/sv2v-Linux/sv2v")
def ibex(fpga):                                  # Ibex and its wrapper as Verilog
    I = "third_party/ibex"; P = f"{I}/vendor/lowrisc_ip/ip"; C = f"{I}/dv/uvm/core_ibex/common/prim"; out = B / f"ibex_{'fpga' if fpga else 'sim'}.v"
    pk = [f"{C}/prim_pkg.sv"] + [f"{P}/prim/rtl/prim_{p}_pkg.sv" for p in "ram_1p secded util mubi count cipher".split()] + [f"{I}/rtl/ibex_pkg.sv"]
    subprocess.run([SV2V, "-DSYNTHESIS", "-DYOSYS", *(["-DFPGA"] if fpga else []), "-DRVFI", f"-I{P}/prim/rtl", f"-I{I}/vendor/lowrisc_ip/dv/sv/dv_utils", "-y", f"{I}/rtl",
                    "-y", C, "-y", f"{P}/prim/rtl", "-y", f"{P}/prim_generic/rtl", "--top=ibex_hi_core", *pk,
                    *(["rtl/fpga/prim_clock_gating.sv"] if fpga else []), "rtl/ibex_hi_core.sv", "-w", str(out)], check=True)
    t = out.read_text()
    for m in "prim_generic_ram_1p prim_ram_1p prim_ram_1p_adv prim_ram_1p_scr prim_prince prim_subst_perm prim_lfsr ibex_icache ibex_lockstep ibex_dummy_instr".split():
        t = re.sub(rf"(?ms)^module {m} \(.*?^endmodule\n", "", t)      # only in options of Ibex that are off
    # the instruction tracer inside ibex_core (observation only, not used by the lookahead) reads signals of submodules: tied to 0
    a = t.index("module ibex_core ("); b = t.index("endmodule", a)
    t = t[:a] + re.sub(r"(?<![.\w$])(?:cs_registers_i|id_stage_i|if_stage_i)\.[\w.]+(?:\[[^\]]*\])*", "32'd0", t[a:b]) + t[b:]
    # signals inside the core that the wrapper reads: declared, and joined to the real ones when Yosys flattens the design
    W = {"pc_id": 32, "if_stage_i.pc_if_o": 32, "cs_registers_i.mie_q": 18, "csr_mtvec": 32, "rf_waddr_wb": 5, "rf_wdata_wb": 32,
         "id_stage_i.controller_i.ctrl_fsm_cs": 4, "id_stage_i.controller_i.ctrl_fsm_ns": 4}
    a = t.index("module ibex_hi_core"); b = t.index("endmodule", a); m = t[a:b]
    names = sorted(set(re.findall(r"\bu_top\.[\w.]+", m)), key=len, reverse=True)
    m = re.sub(r"\bu_top\.[\w.]+", lambda x: "\\" + x[0] + " ", m)
    dec = "".join(f"(* hierconn *) wire [{W.get(n[len('u_top.u_ibex_core.'):], 1) - 1}:0] \\{n} ;\n" for n in names)
    rf = "u_top.gen_regfile_ff.register_file_i.rf_reg"
    dec += f"(* hierconn *) wire [1023:0] \\{rf} ;\ngenvar fi; generate for (fi = 0; fi < 32; fi = fi + 1) begin : f_o assign f_regs[32*fi +: 32] = \\{rf} [32*(31-fi) +: 32]; end endgenerate\n"
    j = m.index(");\n", m.index("(")) + 3
    return t[:a] + "module ibex_hi_core (f_regs," + m[m.index("(") + 1:j] + "output wire [1023:0] f_regs;\n" + dec + m[j:] + t[b:]
def instrument(F, core):
    F = dict(F)
    if core == "ibex":
        for c in CORE: del F[f"rtl/core/{c}.v"]
    k = "rtl/core/regfile.v"
    if core == "sc": F[k] = last_end(sub(F[k], "    output     [31:0] rdata2     // read data 2\n", "    output     [31:0] rdata2, output [1023:0] f_regs\n"),
                    "genvar fi; generate for (fi = 0; fi < 32; fi = fi + 1) begin : f_o assign f_regs[32*fi +: 32] = regs[fi]; end endgenerate")
    k = "rtl/core/riscv_core.v"
    if core == "sc": F[k] = sub(sub(F[k], ".wdata(wb_data), .rdata1(reg_rdata1)", ".f_regs(f_regs), .wdata(wb_data), .rdata1(reg_rdata1)"),
               "    output            rf_we, ", "    output [1023:0] f_regs, output            rf_we, ")
    k = "rtl/fpga/fpga_local_mem.v"
    F[k] = last_end(sub(F[k], "    output     [33:0] st_hentry,\n", "    output     [33:0] st_hentry, input [31:0] f_pc, output [33:0] f_e, output [33:0] f_h,\n"),
                    "    assign f_e = st[f_pc[AW+1:2]], f_h = st[st_haddr[AW+1:2]];")
    k = "rtl/mc_soc.v"
    t = sub(F[k], "        .rf_we(rf_we), .rf_rd(rf_rd)", "        .f_regs(f_regs), .rf_we(rf_we), .rf_rd(rf_rd)")
    t = sub(t, "    wire [31:0] imem_addr, imem_rdata;\n", "    wire [31:0] imem_addr, imem_rdata; wire [1023:0] f_regs; wire [33:0] f_tab_e, f_tab_h;\n")
    t = sub(t, ".st_haddr(core_irq_handler),", ".st_haddr(core_irq_handler), .f_pc(la_pc), .f_e(f_tab_e), .f_h(f_tab_h),")
    t = sub(t, "    input               init_defer, ", "    input f_tw, input [3:0] f_ta, input [33:0] f_td,\n    input               init_defer, ")
    if core == "ibex": t = sub(t, "cpu.la_valid; ", "\\cpu.la_valid ; (* hierconn *) wire \\cpu.la_valid ; ")
    F[k] = last_end(t, read("formal/la_st_props.vh"))
    return F

LS, SOC, MEM = "rtl/lookahead_st.v", "rtl/mc_soc.v", "rtl/fpga/fpga_local_mem.v"
MUT = {   # name: (file, text, broken text, builds)
 "LIMIT":        (SOC, "32'h1000_0000 - (2 * LOOK + 2) * 2048", "32'h1000_0000 - (2 * LOOK + 1) * 2048", "sim"),
 "AT_LIMIT":     (SOC, "(rf_wdata < ST_LIMIT)", "(rf_wdata <= ST_LIMIT)", "sim"),
 "NO_MASK":      (LS, "entry[32] & ~|(entry[31:0] & ~safe_in)", "entry[32]", "sim"),
 "NO_MIE":       (LS, "(~irq_en | hnd_ok)", "1'b1", "sim"),
 "NO_QI":        (LS, " & entry[33]", "", "sim"),
 "NO_HANDLER_Q": (LS, " & hentry[32]", "", "sim"),
 "NO_HANDLER_MASK": (LS, " & ~|(hentry[31:0] & ~safe_in)", "", "sim"),
 "LATE_ENTRY":   (SOC, ".st_addr(imem_addr_next), .st_entry(st_entry)", ".st_addr(imem_addr), .st_entry(st_entry)", "fpga2"),
 "NO_VALID":     (SOC, "wire hi_quiet_la = la_valid & (", "wire hi_quiet_la = (", "sim"),      # Ibex: no instruction in ID/EX
 "OLD_HANDLER":  (MEM, "h[32] & (ha_q == ha)", "h[32]", "fpga2"),
}
def prove(job):
    core, build, L, mut = job
    d = B / f"{core}_{build}_{L}_{mut or 'design'}"; d.mkdir(exist_ok=True)
    src = dict(F)
    if mut: f, a, b, _ = MUT[mut]; src[f] = sub(src[f], a, b)
    src = instrument(src, core)
    if core == "ibex": src["ibex.v"] = IB[build != "sim"]
    names = []
    for f, t in src.items(): p = d / pathlib.Path(f).name; p.write_text(t); names.append(str(p))
    half = build != "sim" or core == "ibex"               # both clock edges are used (FPGA memories; clock gate of Ibex)
    defs = {"sim": "-DNO_LA2", "fpga1": "-DFPGA", "fpga2": "-DFPGA -DST_FULL"}[build] + (" -DF_HALF" if half else "") + (" -DIBEX_CORE" if core == "ibex" else "")
    clk = "clk2fflogic; " if half else ""
    log = d / "log.txt"
    s = (f"read_verilog -sv -formal {defs} {' '.join(names)}; chparam -set LAT {L} -set LOOK {L} -set RAM_WORDS {WORDS} mc_soc; "
         + "".join(f"blackbox {m}; " for m in FREE) + "hierarchy -top mc_soc; proc; flatten; "
         + "".join(f"expose -evert t:{m} t:$paramod*{m}*; " for m in FREE)
         + f"opt -full; memory; opt -full; {clk}opt -full; stat; sat -tempinduct -prove-asserts -set-assumes -seq 1 -maxsteps 12 mc_soc")
    try: subprocess.run(["yosys", "-q", "-l", str(log), "-p", s], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, timeout=600)
    except subprocess.TimeoutExpired: return job, "timeout"
    t = log.read_text()
    r = "error" if "ERROR" in t else "proven" if "Induction step proven: SUCCESS" in t else "refuted" if "base case: FAIL" in t else "open"
    return job, r
if __name__ == "__main__":
    LAT = [int(a) for a in sys.argv[1:] if a.isdigit()] or [2, 4, 8, 16]
    cores = [a for a in sys.argv[1:] if not a.isdigit()] or ["sc", "ibex"]
    if "ibex" in cores: IB = {f: ibex(f) for f in (True, False)}
    jobs = [(c, b, L, None) for c in cores for L in LAT for b in ("sim", "fpga1", "fpga2")]
    jobs += [(c, MUT[m][3], L, m) for L in LAT for m in MUT for c in ("ibex" if m == "NO_VALID" else "sc",) if c in cores]
    out = []
    with cf.ThreadPoolExecutor(int(os.environ.get("JOBS", 3))) as ex:
        for (c, b, L, m), r in ex.map(prove, jobs):
            ok = r == ("refuted" if m else "proven"); out.append(f"{c} L={L} {b} {m or 'design'}: {r} {'ok' if ok else 'BAD'}"); print(out[-1], flush=True)
    out.append("CHECK FAIL" if any("BAD" in o for o in out) else "CHECK OK"); print(out[-1])
    pathlib.Path("results/formal_la_st.txt").write_text("\n".join(out) + "\n")
