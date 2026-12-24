// mc_regs.v — memory-mapped control registers of the MC arbiter.
//
// Only the HI core (master 0) can reach them; it plays the role of the
// trusted system manager (in a product: the hypervisor / RTOS kernel).
//
//   0x1100_0000  POLICY   rw  0 = RR, 1 = FP, 2 = MC, 3 = MC-FP
//   0x1100_0004  MODE     r : current mode (0 = LO, 1 = HI)
//                         w : 1 -> enter HI mode, 0 -> return to LO mode
//   0x1100_0008  PERIOD   rw  regulation period in cycles (0 = no regulation)
//   0x1100_000C  CRIT     rw  bit i = 1 -> master i is HI-criticality
//   0x1100_0010  SWITCHES r   number of LO->HI switches made by software (writes to MODE)
//   0x1100_0020 + 4*i  BUDGET[i]  rw  grants per period for master i
//
// Reset values come from the init_* ports, so a testbench can choose the
// configuration per run without recompiling the program.

module mc_regs #(
    parameter N  = 4,
    parameter BW = 16,
    parameter PW = 16
)(
    input              clk,
    input              reset,
    // CPU side (decoded by the SoC: sel = address is in 0x1100_xxxx)
    input              sel,
    input              we,
    input      [7:0]   addr,        // byte offset inside the block
    input      [31:0]  wdata,
    output reg [31:0]  rdata,
    // reset values
    input      [1:0]   init_policy,
    input      [N-1:0] init_crit,
    input      [PW-1:0] init_period,
    input      [N*BW-1:0] init_budget,
    input              init_mode,
    // to / from the arbiter
    output reg [1:0]   policy,
    output reg [N-1:0] crit,
    output reg [PW-1:0] period,
    output reg [N*BW-1:0] budget,
    output             mode_set,
    output             mode_clr,
    input              mode
);
    reg        boot;               // applies init_mode once after reset
    reg [31:0] switches;
    wire       wr       = sel & we;
    wire       wr_mode  = wr && addr == 8'h04;
    assign mode_set = (wr_mode &&  wdata[0]) || (boot &&  init_mode);
    assign mode_clr =  wr_mode && !wdata[0];

    integer i;
    always @(posedge clk) begin
        if (reset) begin
            policy <= init_policy; crit <= init_crit; period <= init_period;
            budget <= init_budget; boot <= 1'b1; switches <= 0;
        end else begin
            boot <= 1'b0;
            if (mode_set && !mode) switches <= switches + 1;
            if (wr) begin
                case (addr)
                    8'h00: policy <= wdata[1:0];
                    8'h08: period <= wdata[PW-1:0];
                    8'h0C: crit   <= wdata[N-1:0];
                    default: ;
                endcase
                for (i = 0; i < N; i = i + 1)
                    if (addr == 8'h20 + 4*i) budget[i*BW +: BW] <= wdata[BW-1:0];
            end
        end
    end

    always @* begin
        rdata = 32'd0;
        case (addr)
            8'h00: rdata = {30'd0, policy};
            8'h04: rdata = {31'd0, mode};
            8'h08: rdata = period;
            8'h0C: rdata = crit;
            8'h10: rdata = switches;
            default: ;
        endcase
        for (i = 0; i < N; i = i + 1)
            if (addr == 8'h20 + 4*i) rdata = budget[i*BW +: BW];
    end
endmodule
