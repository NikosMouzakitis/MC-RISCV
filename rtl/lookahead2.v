// lookahead2.v -- request lookahead with control flow and pointer tracking (MC-RISCV).
//
// Same contract as lookahead.v: hi_quiet = 1 only when it is CERTAIN that the
// HI core makes no shared-bus request (address 0x2xxx_xxxx, see core_port.v)
// in the next W instructions (>= W cycles), so an LO access granted now
// cannot delay it. Interrupts must be disabled (irq_en = 0).
//
// What it adds over lookahead.v (which accepts only W straight-line ALU
// instructions):
//   * branches: BOTH successors are followed; jal: the target is followed
//     (a tree of all paths of W instructions, 2^W - 1 nodes)
//   * loads/stores are allowed when their base register is a "safe local
//     pointer": its value is < 0x1000_0000 - (W+1)*2048, so base + imm12
//     cannot reach 0x2xxx_xxxx, even after W-1 addi steps
//       - safe_in: one bit per register, kept by the SoC from the core's
//         register write port (rf_we/rf_rd/rf_wdata)
//       - inside the window: addi rd, rs1 from a safe rs1 -> rd safe;
//         lui of a value below the limit -> rd safe; any other write -> unsafe
//   * jalr through ra (x1), when ra is not written earlier on the path: the
//     target is the current value of ra (ra_in, a copy kept by the SoC)
// Everything else (other jalr, CSR, SYSTEM, FENCE, unknown) ends the window as
// "not quiet".
//
// Node n of the tree reads the instruction at addr[n] (word in word[n]).
// Node 0 is the PC; node n has children 2n+1 (fall-through or the only
// successor) and 2n+2 (branch taken).
//
// Cost note: the tree reads 2^W - 1 instruction words. In a real design the
// control-flow part is static and can be precomputed per instruction by a
// link-time tool (see README); only the register checks are dynamic.

module lookahead2 #(
    parameter W  = 4,
    parameter AW = 32       // instruction address bits kept (the local RAM size)
)(
    input  [31:0]               pc,
    input                       irq_en,
    input  [31:0]               safe_in,    // bit r: register r is a safe local pointer
    input  [31:0]               ra_in,      // current value of x1
    output [(2**W-1)*32-1:0]    addr,       // instruction address of each node
    input  [(2**W-1)*32-1:0]    word,       // instruction word of each node
    output                      hi_quiet
);
    localparam N = 2**W - 1;
    localparam [31:0] LIMIT = 32'h1000_0000 - (W + 1) * 2048;

    // One generate block per node; a node reads its parent's outputs and its
    // children's "good" through hierarchical names (separate signals per node,
    // so simulators and lint see no false combinational loop).
    genvar n;
    generate for (n = 0; n < N; n = n + 1) begin : g_node
        wire [31:0] pc_n;      // instruction address of the node
        wire        valid;     // reached on some path
        wire [31:0] safe;      // safe-pointer bits at the entry of the node
        wire [31:0] wr;        // registers written earlier on the path
        wire        ok;        // this instruction is allowed
        wire        two;       // has a second successor (branch)
        wire [31:0] nx0, nx1;  // successors
        wire [31:0] osafe, owr;
        wire        good;      // whole subtree is quiet (or not reached)

        // ---- inputs from the parent ----
        if (n == 0) begin : g_root
            assign pc_n  = {{(32-AW){1'b0}}, pc[AW-1:0]};
            assign valid = 1'b1;
            assign safe  = safe_in & ~32'd1;
            assign wr    = 32'd0;
        end else if (n % 2 == 1) begin : g_c0
            assign pc_n  = g_node[(n-1)/2].nx0;
            assign valid = g_node[(n-1)/2].valid & g_node[(n-1)/2].ok;
            assign safe  = g_node[(n-1)/2].osafe;
            assign wr    = g_node[(n-1)/2].owr;
        end else begin : g_c1
            assign pc_n  = g_node[(n-1)/2].nx1;
            assign valid = g_node[(n-1)/2].valid & g_node[(n-1)/2].ok & g_node[(n-1)/2].two;
            assign safe  = g_node[(n-1)/2].osafe;
            assign wr    = g_node[(n-1)/2].owr;
        end
        assign addr[n*32 +: 32] = pc_n;

        // ---- decode ----
        wire [31:0] ins = word[n*32 +: 32];
        wire [6:0]  op  = ins[6:0];
        wire [4:0]  rd  = ins[11:7];
        wire [4:0]  rs1 = ins[19:15];
        wire [2:0]  f3  = ins[14:12];
        wire [31:0] imm_i = {{20{ins[31]}}, ins[31:20]};
        wire [31:0] imm_b = {{19{ins[31]}}, ins[31], ins[7], ins[30:25], ins[11:8], 1'b0};
        wire [31:0] imm_j = {{11{ins[31]}}, ins[31], ins[19:12], ins[20], ins[30:21], 1'b0};
        wire [31:0] imm_u = {ins[31:12], 12'd0};

        wire is_alu  = (op == 7'h33) | (op == 7'h13) | (op == 7'h37) | (op == 7'h17);
        wire is_mem  = (op == 7'h03) | (op == 7'h23);
        wire is_br   = (op == 7'h63);
        wire is_jal  = (op == 7'h6F);
        wire is_ret  = (op == 7'h67) & (rs1 == 5'd1) & ~wr[1];
        wire base_ok = safe[rs1];

        assign ok  = is_alu | (is_mem & base_ok) | is_br | is_jal | is_ret;
        assign two = is_br;

        // targets are computed in AW bits: code lives in the local RAM, which
        // the fetch decodes with the same low address bits
        wire [AW-1:0] pc_a = pc_n[AW-1:0];
        wire [AW-1:0] t0   = is_jal ? pc_a + imm_j[AW-1:0] :
                             is_ret ? (ra_in[AW-1:0] + imm_i[AW-1:0]) & ~{{(AW-1){1'b0}}, 1'b1} :
                                      pc_a + 4;
        wire [AW-1:0] t1   = pc_a + imm_b[AW-1:0];
        assign nx0 = {{(32-AW){1'b0}}, t0};
        assign nx1 = {{(32-AW){1'b0}}, t1};

        // ---- register state after this instruction ----
        wire writes  = (is_alu | (op == 7'h03) | is_jal | is_ret) & (rd != 5'd0);
        wire rd_safe = ((op == 7'h13) & (f3 == 3'd0) & base_ok) |      // addi
                       ((op == 7'h37) & (imm_u < LIMIT));             // lui
        assign osafe = writes ? (rd_safe ? safe | (32'd1 << rd) : safe & ~(32'd1 << rd)) : safe;
        assign owr   = writes ? wr | (32'd1 << rd) : wr;

        // ---- quiet only if every reachable node is allowed ----
        if (2 * n + 1 >= N) begin : g_leaf
            assign good = ~valid | ok;
        end else begin : g_inner
            assign good = ~valid | (ok & g_node[2*n+1].good & g_node[2*n+2].good);
        end
    end endgenerate

    assign hi_quiet = ~irq_en & g_node[0].good;
endmodule
