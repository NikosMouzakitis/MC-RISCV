// la_unit_cost.v -- the complete lookahead units as in rtl/mc_soc.v, for scripts/la_cost.py and scripts/ibex_cost.py:
// the rule itself and, for LA2 and LA-ST, the registers it depends on with the logic that keeps them: one safe bit per
// register (comparison of the written value with the limit, decoder of the register number), and for LA2 a copy of ra.
module la_st_unit #(parameter W = 4, IRQ = 0, GATE = 0) (
    input clk, reset, rf_we, input [4:0] rf_rd, input [31:0] rf_wdata,
    input [33:0] entry, hentry, input irq_en, irq_direct, valid, output hi_quiet
);
    localparam [31:0] LIMIT = 32'h1000_0000 - (IRQ ? 2 * W + 2 : W + 1) * 2048;
    reg [31:0] safe;
    always @(posedge clk)
        if (reset) safe <= 32'd0;
        else if (rf_we && rf_rd != 5'd0) safe[rf_rd] <= (rf_wdata < LIMIT);
    wire q;
    lookahead_st #(.IRQ(IRQ)) u(.entry(entry), .hentry(hentry), .safe_in(safe), .irq_en(irq_en), .irq_direct(irq_direct), .hi_quiet(q));
    assign hi_quiet = q & (valid | GATE == 0);      // our core always has an instruction in execution
endmodule

module la2_unit #(parameter W = 4, AW = 17) (
    input clk, reset, rf_we, input [4:0] rf_rd, input [31:0] rf_wdata,
    input [31:0] pc, input irq_en, output [(2**W-1)*32-1:0] addr, input [(2**W-1)*32-1:0] word, output hi_quiet
);
    localparam [31:0] LIMIT = 32'h1000_0000 - (W + 1) * 2048;
    reg [31:0] safe, ra;
    always @(posedge clk)
        if (reset) begin safe <= 32'd0; ra <= 32'd0; end
        else if (rf_we && rf_rd != 5'd0) begin
            safe[rf_rd] <= (rf_wdata < LIMIT);
            if (rf_rd == 5'd1) ra <= rf_wdata;
        end
    lookahead2 #(.W(W), .AW(AW)) u(.pc(pc), .irq_en(irq_en), .safe_in(safe), .ra_in(ra), .addr(addr), .word(word), .hi_quiet(hi_quiet));
endmodule

// LA-ST+irq beside Ibex: a claim only with a valid instruction in the second stage, and only the timer enabled
module la_st_unit_ibex #(parameter W = 4) (
    input clk, reset, rf_we, input [4:0] rf_rd, input [31:0] rf_wdata,
    input [33:0] entry, hentry, input irq_en, instr_valid_id, mie_sw, mie_timer, mie_ext, input [14:0] mie_fast, output hi_quiet
);
    la_st_unit #(.W(W), .IRQ(1), .GATE(1)) u(.clk(clk), .reset(reset), .rf_we(rf_we), .rf_rd(rf_rd), .rf_wdata(rf_wdata), .entry(entry), .hentry(hentry),
        .irq_en(irq_en), .irq_direct(mie_timer & ~mie_sw & ~mie_ext & ~|mie_fast), .valid(instr_valid_id), .hi_quiet(hi_quiet));
endmodule
