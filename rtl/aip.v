// aip.v -- access interval prediction for ONE HI master (baseline, not sound).
//
// After Wittig et al. (SAMOS 2019) and Razilov et al. (SAMOS 2022): the gap to the
// next access is predicted from the gaps seen so far, and the other masters are
// admitted while the predicted rest of the gap is long enough.
//   mode 1  the next gap is as long as the last one
//   mode 2  a table of 2^CTX entries indexed by the last two gaps, with a 2-bit
//           confidence counter; an entry never confirmed falls back to mode 1
// ok = 1: no request in this cycle and (idle + margin <= predicted gap, or no
// request for `timeout` cycles). Nothing makes the prediction right: a HI request
// may come in the next cycle and then waits for the LO access in flight.
module aip #(
    parameter CTX = 6
)(
    input         clk,
    input         reset,
    input  [1:0]  mode,
    input  [15:0] margin,
    input  [15:0] timeout,
    input         hit,          // the HI core requests the shared memory
    output        ok
);
    reg         hit_q;
    reg  [15:0] idle, i1, i2;
    reg  [15:0] tv [0:(1<<CTX)-1];
    reg  [1:0]  tc [0:(1<<CTX)-1];
    wire [CTX-1:0] ix = i1[CTX-1:0] ^ {i2[2:0], i2[CTX-1:3]};
    wire [15:0] pg = (mode == 2'd2 && tc[ix] != 0) ? tv[ix] : i1;
    assign ok = !hit && ((mode != 0 && {1'b0, idle} + {1'b0, margin} <= {1'b0, pg}) || idle >= timeout);
    integer k;
    always @(posedge clk)
        if (reset) begin
            hit_q <= 0; i1 <= 0; i2 <= 0; idle <= 0;
            for (k = 0; k < (1<<CTX); k = k + 1) begin tv[k] <= 0; tc[k] <= 0; end
        end else begin
            hit_q <= hit;
            if (hit) idle <= 0; else if (idle != 16'hffff) idle <= idle + 1'b1;
            if (hit && !hit_q) begin
                if (tv[ix] == idle) tc[ix] <= tc[ix] == 2'd3 ? 2'd3 : tc[ix] + 1'b1;
                else if (tc[ix] == 0) tv[ix] <= idle;
                else tc[ix] <= tc[ix] - 1'b1;
                i2 <= i1; i1 <= idle;
            end
        end
endmodule
