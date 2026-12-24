// csr.v — Control and Status Register file (machine mode subset).
// Holds the CSRs needed for a minimal trap-capable RV32I core, and handles:
//   (a) explicit CSR instructions (csrrw/csrrs/csrrc + immediate forms), and
//   (b) automatic state-saving on a trap, and restoring on mret.
//
// Implemented CSRs:
//   mstatus (0x300) mtvec (0x305) mepc (0x341) mcause (0x342) mtval (0x343)
//   mie (0x304) mip (0x344) mscratch (0x340) mhartid (0xF14, read-only 0)
//   mcycle (0xB00) — free-running cycle counter
//
// MC-RISCV: machine-mode INTERRUPTS (timer, software, external)
//   mip  : MSIP(3), MTIP(7), MEIP(11) mirror the input lines (read-only here;
//          they are cleared at the source: CLINT msip / mtimecmp / device)
//   mie  : enables for those three bits; mstatus.MIE is the global enable
//   irq_pending = mstatus.MIE & |(mip & mie)
//   priority (spec): external > software > timer
//   on an interrupt: mcause = {1, code}, mepc = PC of the instruction that
//   was NOT executed, MPIE <- MIE, MIE <- 0, MPP = M (hard-wired 11)
//   mtvec: MODE 0 = direct (all traps to BASE), MODE 1 = vectored
//          (interrupts to BASE + 4*code, exceptions to BASE)

module csr(
    input             clk,
    input             reset,

    // ---- CSR instruction interface ----
    input             csr_en,       // a CSR instruction is executing
    input      [11:0] csr_addr,     // which CSR
    input      [1:0]  csr_cmd,      // 01=RW, 10=RS, 11=RC (00=none)
    input      [31:0] csr_wval,     // value from rs1 or immediate
    output reg [31:0] csr_rdata,    // old value read out to rd

    // ---- trap interface ----
    input             trap,         // pulse: enter a trap this cycle
    input      [31:0] trap_cause,   // cause code to record in mcause
    input      [31:0] trap_pc,      // PC of the trapping instruction -> mepc
    input      [31:0] trap_val,     // faulting value/addr -> mtval
    input             mret,         // pulse: return from trap (mret instruction)

    output     [31:0] mtvec_out,    // handler address for the exception being taken
    output     [31:0] mepc_out,     // saved PC (for mret redirect)

    // ---- interrupts (MC-RISCV) ----
    input             irq_msip,     // machine software interrupt line (CLINT msip)
    input             irq_mtip,     // machine timer interrupt line (mtime >= mtimecmp)
    input             irq_meip,     // machine external interrupt line
    output            irq_pending,  // an enabled interrupt is waiting
    input             irq_take,     // the core takes it this cycle
    output     [31:0] irq_vector,   // where to jump for it
    output            irq_en,       // MC-RISCV: mstatus.MIE (for the request lookahead)
    output            irq_direct    // MC-RISCV: mtvec MODE 0, every interrupt enters at mtvec_out
);
    // ---- CSR address constants ----
    localparam MSTATUS=12'h300, MIE=12'h304, MTVEC=12'h305,
               MSCRATCH=12'h340, MEPC=12'h341, MCAUSE=12'h342,
               MTVAL=12'h343, MIP=12'h344, MCYCLE=12'hB00, MHARTID=12'hF14;

    // ---- storage ----
    reg [31:0] mstatus, mtvec, mepc, mcause, mtval, mie, mip, mscratch, mcycle;

    wire [31:0] mtvec_base = {mtvec[31:2], 2'b00};
    assign mtvec_out = mtvec_base;

    // ---- interrupts ----
    wire [31:0] mip_live = {20'd0, irq_meip, 3'd0, irq_mtip, 3'd0, irq_msip, 3'd0};
    wire [31:0] irq_act  = mip_live & mie;
    assign irq_pending = mstatus[3] & (irq_act != 0);
    assign irq_en      = mstatus[3];
    assign irq_direct  = ~mtvec[0];
    wire [4:0]  irq_code = irq_act[11] ? 5'd11 : irq_act[3] ? 5'd3 : 5'd7;
    assign irq_vector = mtvec[0] ? mtvec_base + {25'd0, irq_code, 2'b00} : mtvec_base;
    assign mepc_out  = mepc;

    // mstatus bit positions we care about:
    //   MIE  = bit 3  (global interrupt enable, machine mode)
    //   MPIE = bit 7  (previous MIE, saved on trap)
    // ---- read (combinational): select the addressed CSR ----
    always @(*) begin
        case (csr_addr)
            MSTATUS : csr_rdata = mstatus | 32'h0000_1800;   // MPP reads as M
            MIE     : csr_rdata = mie;
            MTVEC   : csr_rdata = mtvec;
            MSCRATCH: csr_rdata = mscratch;
            MEPC    : csr_rdata = mepc;
            MCAUSE  : csr_rdata = mcause;
            MTVAL   : csr_rdata = mtval;
            MIP     : csr_rdata = mip_live;
            MCYCLE  : csr_rdata = mcycle;
            MHARTID : csr_rdata = 32'd0;   // single hart, id 0
            default : csr_rdata = 32'd0;
        endcase
    end

    // Compute the value a CSR instruction would write, given its command.
    // RW = wval; RS = old|wval (set bits); RC = old&~wval (clear bits).
    reg [31:0] csr_next;
    always @(*) begin
        case (csr_cmd)
            2'b01:   csr_next = csr_wval;                 // csrrw
            2'b10:   csr_next = csr_rdata | csr_wval;     // csrrs
            2'b11:   csr_next = csr_rdata & ~csr_wval;    // csrrc
            default: csr_next = csr_rdata;
        endcase
    end

    // ---- write (sequential) ----
    always @(posedge clk) begin
        if (reset) begin
            mstatus<=0; mtvec<=0; mepc<=0; mcause<=0; mtval<=0;
            mie<=0; mip<=0; mscratch<=0; mcycle<=0;
        end else begin
            mcycle <= mcycle + 32'd1;   // free-running counter

            // Priority: a trap or mret overrides an ordinary CSR write this cycle.
            if (irq_take) begin
                mepc   <= trap_pc;                 // the instruction we did not run
                mcause <= {1'b1, 26'd0, irq_code}; // interrupt bit + cause code
                mtval  <= 32'd0;
                mstatus[7] <= mstatus[3];          // MPIE <- MIE
                mstatus[3] <= 1'b0;                // MIE  <- 0
            end else if (trap) begin
                mepc   <= trap_pc;                 // remember where we were
                mcause <= trap_cause;              // why we trapped
                mtval  <= trap_val;                // faulting info
                // save MIE into MPIE, then clear MIE (disable interrupts in handler)
                mstatus[7] <= mstatus[3];          // MPIE <- MIE
                mstatus[3] <= 1'b0;                // MIE  <- 0
            end else if (mret) begin
                // restore: MIE <- MPIE, MPIE <- 1
                mstatus[3] <= mstatus[7];          // MIE  <- MPIE
                mstatus[7] <= 1'b1;                // MPIE <- 1
            end else if (csr_en) begin
                // ordinary CSR instruction write (skip read-only CSRs)
                case (csr_addr)
                    MSTATUS : mstatus <= csr_next;
                    MIE     : mie     <= csr_next & 32'h0000_0888; // MSIE, MTIE, MEIE
                    MTVEC   : mtvec   <= csr_next & 32'hFFFF_FFFD; // MODE 0 or 1
                    MSCRATCH: mscratch<= csr_next;
                    MEPC    : mepc    <= csr_next;
                    MCAUSE  : mcause  <= csr_next;
                    MTVAL   : mtval   <= csr_next;
                    MIP     : ;   // MSIP/MTIP/MEIP are read-only here
                    MCYCLE  : mcycle  <= csr_next;
                    // MHARTID is read-only: ignore writes
                    default : ; // unknown CSR: ignore
                endcase
            end
        end
    end
endmodule
