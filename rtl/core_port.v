// core_port.v — connects a core's data port to the shared bus.
//
// The core sees one memory map; this block decides per access:
//   address 0x2xxx_xxxx -> SHARED: issue a bus transaction, stall the core
//                          (dmem_wait = 1) until the ack arrives
//   anything else        -> not ours (local RAM / MMIO answer in 1 cycle)
//
//   IDLE --(shared access, gnt)--> BUSY --(ack)--> IDLE
//   dmem_wait is 1 from the first cycle of the access until the ack cycle;
//   in the ack cycle it drops, so the core commits the load/store exactly
//   then, with rdata = bus_rdata.
// A shared access therefore costs the core (wait for grant) + LAT + 1 cycles
// instead of 1.

module core_port (
    input             clk,
    input             reset,
    // from / to the core
    input             dmem_req,
    input             dmem_wr,
    input      [31:0] dmem_addr,
    input      [31:0] dmem_wdata,
    input      [3:0]  dmem_be,
    output            is_shared,
    output            dmem_wait,
    // to / from the arbiter
    output            bus_req,
    output     [31:0] bus_addr,
    output            bus_we,
    output     [31:0] bus_wdata,
    output     [3:0]  bus_be,
    input             bus_gnt,
    input             bus_ack
);
    localparam IDLE = 1'b0, BUSY = 1'b1;
    reg state;

    assign is_shared = (dmem_addr[31:28] == 4'h2);
    wire   access    = dmem_req & is_shared;

    assign bus_req   = access & (state == IDLE);
    assign bus_addr  = dmem_addr;
    assign bus_we    = dmem_wr;
    assign bus_wdata = dmem_wdata;
    assign bus_be    = dmem_be;

    assign dmem_wait = access & ~(state == BUSY & bus_ack);

    always @(posedge clk) begin
        if (reset)                         state <= IDLE;
        else if (state == IDLE && bus_gnt) state <= BUSY;
        else if (state == BUSY && bus_ack) state <= IDLE;
    end
endmodule
