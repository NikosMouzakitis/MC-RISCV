// traffic_gen.v — a LO-criticality bus master ("memory hog").
//
// Stands in for a LO core running memory-heavy, non-critical software. It
// walks through its own region of shared memory, one word at a time:
//   * every WR_EVERY-th access is a write, the others are reads
//   * after each completed access it idles `gap` cycles before the next one
//     gap = 0 : back-to-back, it re-requests in the very cycle of its ack
//               (the worst attacker the bus allows)
//   * burst > 1: accesses come in bursts of `burst` beats, back to back
//     within the burst, `lock` on every beat but the last (mc_arbiter: a
//     non-preemptive burst, as a DMA engine's); the gap is between bursts.
//     burst = 0 or 1: single accesses, as before
// The region is private to this generator, so it never corrupts HI data:
// it interferes ONLY through timing, which is exactly what we measure.

module traffic_gen #(
    parameter [31:0] BASE     = 32'h2000_1000,  // byte address of the region
    parameter        WORDS    = 1024,           // region size (power of 2)
    parameter        WR_EVERY = 4
)(
    input             clk,
    input             reset,
    input             en,
    input      [15:0] gap,
    input      [15:0] burst,         // beats per burst (0, 1: single accesses)
    // bus
    output            req,
    output     [31:0] addr,
    output            we,
    output     [31:0] wdata,
    output     [3:0]  be,
    output            lock,          // this beat is not the burst's last
    input             gnt,
    input             ack,
    input      [31:0] rdata,
    // statistics
    output reg [31:0] done_cnt
);
    localparam S_GAP = 2'd0, S_REQ = 2'd1, S_WAIT = 2'd2;
    reg [1:0]  state;
    reg [15:0] gcnt;
    reg [31:0] seq;              // access number -> address and r/w choice
    reg [15:0] bidx;             // beat of access seq within its burst

    wire        last  = (burst <= 16'd1) || (bidx == burst - 16'd1);
    wire [15:0] nb    = last ? 16'd0 : bidx + 16'd1;
    // the request currently on the bus belongs to `cur`
    wire       chain  = (state == S_WAIT) && ack && en && (gap == 0 || !last);
    wire [31:0] cur   = chain ? seq + 1 : seq;
    wire [15:0] cur_b = chain ? nb : bidx;
    assign lock  = (burst > 16'd1) && (cur_b != burst - 16'd1);

    assign req   = (state == S_REQ) || chain;
    assign addr  = BASE + ((cur % WORDS) << 2);
    assign we    = (cur % WR_EVERY) == (WR_EVERY - 1);
    assign wdata = cur ^ 32'hA5A5_0000;
    assign be    = 4'hF;

    always @(posedge clk) begin
        if (reset) begin
            state <= S_GAP; gcnt <= 0; seq <= 0; done_cnt <= 0; bidx <= 0;
        end else case (state)
            S_GAP:  if (gcnt != 0) gcnt <= gcnt - 1'b1;
                    else if (en)   state <= S_REQ;
            S_REQ:  if (gnt) state <= S_WAIT;
            S_WAIT: if (ack) begin
                        done_cnt <= done_cnt + 1;
                        seq      <= seq + 1;
                        bidx     <= nb;
                        if (chain) begin
                            state <= gnt ? S_WAIT : S_REQ;
                        end else begin
                            state <= S_GAP; gcnt <= (gap == 0) ? 0 : gap - 1'b1;
                        end
                    end
            default: state <= S_GAP;
        endcase
    end
endmodule
