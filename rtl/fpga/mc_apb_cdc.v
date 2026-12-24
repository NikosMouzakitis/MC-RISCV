// mc_apb_cdc.v -- mc_fpga_top behind an APB clock-domain crossing, for the
// Icicle kit: the MSS reaches it through FIC3 (APB, pclk = 50 MHz), while the
// SoC runs on its own slower clock mclk (it meets timing up to about 39 MHz).
//
// Each APB access is handed to the mclk domain with a toggle handshake (two
// flip-flop synchronisers both ways): the pclk side latches address, data and
// direction, toggles req_t and holds pready low; the mclk side sees the
// toggle, performs one single-cycle access (psel = penable = 1) on
// mc_fpga_top, captures prdata and toggles ack_t back; the pclk side then
// completes the transfer with pready = 1. a_q, d_q and w_q are stable from
// before the request toggle until after the acknowledge, and r_q from before
// the acknowledge until the next request, so only req_t and ack_t cross
// unsynchronised. The measurements count mclk cycles, so the results do not
// depend on either clock frequency.
module mc_apb_cdc #(
    parameter LAT       = 4,
    parameter RAM_WORDS = 32768
)(
    // APB, pclk domain
    input             pclk,
    input             presetn,
    input             psel,
    input             penable,
    input             pwrite,
    input      [31:0] paddr,
    input      [31:0] pwdata,
    output     [31:0] prdata,
    output            pready,
    output            pslverr,
    // the SoC clock
    input             mclk,
    output            led_run,
    output            led_done
);
    assign pslverr = 1'b0;

    // ---------------- pclk domain ----------------
    reg        busy, done, req_t, w_q;
    reg [19:0] a_q;
    reg [31:0] d_q;
    (* syn_preserve = 1 *) reg ack_s1, ack_s2;
    wire       ack_t;
    always @(posedge pclk or negedge presetn) begin
        if (!presetn) begin
            ack_s1 <= 1'b0; ack_s2 <= 1'b0;
        end else begin
            ack_s1 <= ack_t; ack_s2 <= ack_s1;
        end
    end
    always @(posedge pclk or negedge presetn) begin
        if (!presetn) begin
            busy <= 1'b0; done <= 1'b0; req_t <= 1'b0;
            w_q <= 1'b0; a_q <= 20'd0; d_q <= 32'd0;
        end else begin
            done <= 1'b0;
            if (psel && penable && !busy && !done) begin
                busy  <= 1'b1;
                a_q   <= paddr[19:0];
                d_q   <= pwdata;
                w_q   <= pwrite;
                req_t <= ~req_t;
            end else if (busy && ack_s2 == req_t) begin
                busy <= 1'b0;
                done <= 1'b1;
            end
        end
    end
    reg [31:0] r_q;
    assign pready = done;
    assign prdata = r_q;

    // ---------------- mclk domain ----------------
    (* syn_preserve = 1 *) reg mrst_s1, mrst_s2;
    always @(posedge mclk or negedge presetn) begin
        if (!presetn) begin
            mrst_s1 <= 1'b0; mrst_s2 <= 1'b0;
        end else begin
            mrst_s1 <= 1'b1; mrst_s2 <= mrst_s1;
        end
    end
    wire mrstn = mrst_s2;

    (* syn_preserve = 1 *) reg req_s1, req_s2;
    reg seen, go, ack_q;
    always @(posedge mclk or negedge mrstn) begin
        if (!mrstn) begin
            req_s1 <= 1'b0; req_s2 <= 1'b0;
        end else begin
            req_s1 <= req_t; req_s2 <= req_s1;
        end
    end
    wire [31:0] t_prdata;
    always @(posedge mclk or negedge mrstn) begin
        if (!mrstn) begin
            seen <= 1'b0; go <= 1'b0; ack_q <= 1'b0;
        end else begin
            go <= 1'b0;
            if (req_s2 != seen && !go) begin
                go   <= 1'b1;
                seen <= req_s2;
            end
            if (go) ack_q <= seen;
        end
    end
    always @(posedge mclk) if (go) r_q <= t_prdata;
    assign ack_t = ack_q;

    wire t_pready, t_pslverr;
    mc_fpga_top #(.LAT(LAT), .RAM_WORDS(RAM_WORDS)) top(
        .clk(mclk), .presetn(mrstn),
        .psel(go), .penable(go), .pwrite(go & w_q),
        .paddr(a_q), .pwdata(d_q), .prdata(t_prdata),
        .pready(t_pready), .pslverr(t_pslverr),
        .led_run(led_run), .led_done(led_done)
    );
endmodule
