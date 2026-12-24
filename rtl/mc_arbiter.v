// mc_arbiter.v — criticality-aware arbiter for one shared memory.
//
// N bus masters share one memory port. The bus is NON-pipelined and
// NON-preemptive: one transaction at a time; once granted, it runs to its ack.
//
// ---------------------------------------------------------------------------
// Master protocol (same for every master)
//   1. raise req[i] with addr/we/wdata/be; hold them stable
//   2. gnt[i] pulses for one cycle (combinational, same cycle) -> request taken
//   3. later ack[i] pulses for one cycle; for reads, rdata is valid that cycle
//   A master may raise req again in the same cycle it receives ack.
//
// Memory-side protocol
//   m_req pulses with the granted request; memory answers with m_ack (+m_rdata)
//   one or more cycles later. A new m_req may be issued in the m_ack cycle,
//   so the bus is busy exactly LAT cycles per transaction.
//
// ---------------------------------------------------------------------------
// Policies (cfg_policy)
//   0 RR : round-robin among all requesters. Criticality-unaware (baseline,
//          what a commodity interconnect does). HI waits up to (N-1) transfers.
//   1 FP : fixed priority. Every HI master beats every LO master; ties by
//          lowest index. HI waits at most one in-flight transfer, but LO can
//          be starved completely (no guarantee for LO).
//   2 MC : mixed-criticality, = round-robin plus two mechanisms:
//          * budget regulation (MemGuard in hardware): each LO master may win
//            at most cfg_budget[i] grants per regulation period of cfg_period
//            cycles. HI masters are never regulated.
//            -> HI interference per period <= sum(LO budgets) * LAT  (bounded,
//               independent of what the LO software does)
//            -> LO keeps a guaranteed share (unlike FP).
//            cfg_period == 0 disables regulation (MC then behaves like RR).
//          * criticality mode: in HI mode no LO master is granted at all.
//            HI then sees at most one in-flight LO transfer (LAT-1 cycles).
//   3 MCFP: MC eligibility (budget regulation, criticality mode) with the
//          selection of FP: a HI request always beats LO requests. Policies 0-2
//          do not depend on it.
//
// Bursts (lock): a master that raises lock[i] with a granted request keeps
// the bus reserved for its next request (the next beat of a non-preemptive
// burst, as an AXI burst at a memory controller): while it presents that
// request, no other master is granted, whatever the policy, budget or mode.
// When it does not present it in a free cycle (e.g. its request is masked
// upstream, mc_xbar req_en), the reservation ends. lock = 0: no bursts, the
// arbiter behaves exactly as before.
//
// Mode: mode_set (pulse) -> HI mode, mode_clr (pulse) -> LO mode. Today the
// HI core drives these via mc_regs; in the next step a hardware budget
// monitor will raise mode_set on its own when a HI task overruns.
// The mode only affects policy MC.
// cfg_defer = 1 models the assumption of Awan et al. (RTCSA 2018): a mode_set
// only takes effect at the next regulation-period boundary (the new budgets
// apply from the next period); until then LO masters keep their LO budgets.
// cfg_defer = 0 (default): HI mode starts in the next cycle.
// ---------------------------------------------------------------------------

module mc_arbiter #(
    parameter N  = 4,            // number of masters
    parameter BW = 16,           // budget counter width
    parameter PW = 16            // period counter width
)(
    input                   clk,
    input                   reset,

    // ---- masters (flattened arrays; master i uses slice i) ----
    input      [N-1:0]      req,
    input      [N*32-1:0]   addr,
    input      [N-1:0]      we,
    input      [N*32-1:0]   wdata,
    input      [N*4-1:0]    be,
    output reg [N-1:0]      gnt,
    output     [N-1:0]      ack,
    output     [31:0]       rdata,

    // ---- memory side ----
    output                  m_req,
    output     [31:0]       m_addr,
    output                  m_we,
    output     [31:0]       m_wdata,
    output     [3:0]        m_be,
    input                   m_ack,
    input      [31:0]       m_rdata,

    // ---- configuration ----
    input      [1:0]        cfg_policy,
    input      [N-1:0]      cfg_crit,      // 1 = HI-criticality master
    input      [PW-1:0]     cfg_period,    // regulation period in cycles (0 = off)
    input      [N*BW-1:0]   cfg_budget,    // grants per period, per LO master
    input                   cfg_defer,     // 1: HI mode starts at the next period tick
    input                   lo_block,      // budget monitor (credit): no LO grant now
    input                   lo_free,       // lookahead: an LO grant now cannot delay HI
    input                   la_mode,       // lookahead on: HI grants do not move the RR pointer,
                                           // so the short quiet windows rotate over all LO masters
    input                   mode_set,
    input                   mode_clr,
    input      [N-1:0]      lock,          // burst: this request is not the burst's last beat

    // ---- status ----
    output reg              mode,          // 0 = LO mode, 1 = HI mode
    output                  period_tick,   // 1 in the cycle budgets refill
    output     [N*BW-1:0]   budget_left
);
    localparam P_RR = 2'd0, P_FP = 2'd1, P_MC = 2'd2, P_MCFP = 2'd3;
    wire mc_elig  = (cfg_policy == P_MC) || (cfg_policy == P_MCFP);   // MC eligibility
    wire fp_sel   = (cfg_policy == P_FP) || (cfg_policy == P_MCFP);   // fixed-priority selection

    function integer clog2(input integer v);
        integer k; begin clog2 = 0; for (k = v - 1; k > 0; k = k >> 1) clog2 = clog2 + 1; end
    endfunction
    localparam IW = (N > 1) ? clog2(N) : 1;
    localparam integer  LAST_I = N - 1;
    localparam [IW-1:0] LAST   = LAST_I[IW-1:0];

    // ================= bus occupancy =================
    reg          busy;      // a transaction is in flight
    reg [IW-1:0] owner;     // ... owned by this master
    wire         free = ~busy | m_ack;   // can grant this cycle

    // ================= regulation period =================
    reg  [PW-1:0] pcnt;
    wire          reg_on = mc_elig && (cfg_period != 0);
    assign period_tick = reg_on && (pcnt == 0);

    reg  [BW-1:0] bcnt [0:N-1];          // budget left this period
    // budget as seen this cycle: refilled on the tick cycle
    wire [BW-1:0] beff [0:N-1];
    genvar g;
    generate for (g = 0; g < N; g = g + 1) begin : g_eff
        assign beff[g] = period_tick ? cfg_budget[g*BW +: BW] : bcnt[g];
        assign budget_left[g*BW +: BW] = bcnt[g];
    end endgenerate

    // ================= eligibility =================
    // A requester may be granted only if the policy allows it right now.
    reg          rsv_on;                     // the bus is reserved for a burst ...
    reg [IW-1:0] rsv;                        // ... of this master
    wire         rsv_hold = rsv_on && req[rsv];
    reg mode_pend;                           // deferred mode_set waiting for the tick
    wire mode_eff = mode | (mode_pend & period_tick);
    reg [N-1:0] elig;
    integer i;
    always @* begin
        for (i = 0; i < N; i = i + 1) begin
            if (rsv_hold)
                elig[i] = req[i] && (i == rsv);          // the next beat of a burst
            else if (cfg_crit[i])
                elig[i] = req[i];                        // HI: never blocked
            else if (lo_free)
                elig[i] = req[i];                        // harmless to HI: always allowed
            else if (lo_block)
                elig[i] = 1'b0;                          // interference credit used up
            else if (!mc_elig)
                elig[i] = req[i];                        // LO, non-MC policy
            else if (mode_eff)
                elig[i] = 1'b0;                          // MC, HI mode: LO blocked
            else
                elig[i] = req[i] && (!reg_on || beff[i] != 0);  // LO, budgeted
        end
    end

    // ================= selection =================
    reg  [IW-1:0] rr_last;   // last granted master (round-robin pointer)
    reg  [IW-1:0] sel;
    reg           found;
    integer k, idx;
    always @* begin
        sel = 0; found = 1'b0; idx = 0;
        if (fp_sel) begin
            // HI masters first, lowest index wins ...
            for (i = N - 1; i >= 0; i = i - 1)
                if (elig[i] && cfg_crit[i]) begin sel = i[IW-1:0]; found = 1'b1; end
            // ... then LO masters, lowest index wins
            if (!found)
                for (i = N - 1; i >= 0; i = i - 1)
                    if (elig[i]) begin sel = i[IW-1:0]; found = 1'b1; end
        end else begin
            // RR and MC: round-robin, starting after the last granted master
            for (k = N; k >= 1; k = k - 1) begin
                idx = (rr_last + k) % N;
                if (elig[idx]) begin sel = idx[IW-1:0]; found = 1'b1; end
            end
        end
    end

    always @* begin
        gnt = {N{1'b0}};
        if (free && found) gnt[sel] = 1'b1;
    end
    wire granted = |gnt;

    // ================= memory side mux =================
    assign m_req   = granted;
    assign m_addr  = addr [sel*32 +: 32];
    assign m_we    = we   [sel];
    assign m_wdata = wdata[sel*32 +: 32];
    assign m_be    = be   [sel*4  +: 4];

    // ack is routed to the owner of the finishing transaction
    generate for (g = 0; g < N; g = g + 1) begin : g_ack
        assign ack[g] = busy && m_ack && (owner == g);
    end endgenerate
    assign rdata = m_rdata;

    // ================= state =================
    always @(posedge clk) begin
        if (reset) begin
            busy <= 1'b0; owner <= 0; rr_last <= LAST; mode <= 1'b0; pcnt <= 0;
            mode_pend <= 1'b0; rsv_on <= 1'b0; rsv <= 0;
        end else begin
            if (granted) begin rsv_on <= lock[sel]; rsv <= sel; end
            else if (free && !rsv_hold) rsv_on <= 1'b0;
            if (granted) begin
                busy <= 1'b1; owner <= sel;
                if (!(la_mode && cfg_crit[sel])) rr_last <= sel;
            end else if (m_ack) begin
                busy <= 1'b0;
            end

            if (mode_set && cfg_defer && reg_on && !mode) mode_pend <= 1'b1;
            else if (mode_set)  mode <= 1'b1;
            else if (mode_clr) begin mode <= 1'b0; mode_pend <= 1'b0; end
            if (mode_pend && period_tick && !mode_clr) begin mode <= 1'b1; mode_pend <= 1'b0; end

            if (!reg_on)        pcnt <= 0;
            else if (pcnt == 0) pcnt <= cfg_period - 1'b1;
            else                pcnt <= pcnt - 1'b1;
        end
    end

    always @(posedge clk) begin
        for (i = 0; i < N; i = i + 1) begin
            if (reset)
                bcnt[i] <= 0;
            else if (gnt[i] && !cfg_crit[i] && reg_on)
                bcnt[i] <= beff[i] - (beff[i] != 0);  // spend one grant (free grants at 0 cost nothing)
            else
                bcnt[i] <= beff[i];            // hold, or refill on tick
        end
    end
endmodule
