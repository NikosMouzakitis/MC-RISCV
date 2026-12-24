#!/bin/bash
# formal_single.sh -- k-induction proof of the single-core platform's admission, its credit
# and its C_LO switch (formal/single_la.v), and the broken variants that must fail.
# usage: scripts/formal_single.sh [LAT ...] (default 2 4 8 16)      output: results/formal_single.txt
# The design's own files are used; copies in build/formal1 only get outputs for their state.
cd "$(dirname "$0")/.."; F=build/formal1; mkdir -p $F; rm -f $F/*
sed 's/^    output     \[N\*BW-1:0\]   budget_left$/    output [N*BW-1:0] budget_left, output f_busy, output [7:0] f_owner, output f_rsv, output f_mode, output f_pend/; s/^endmodule/assign f_busy = busy; assign f_owner = owner; assign f_rsv = rsv_on; assign f_mode = mode; assign f_pend = mode_pend;\nendmodule/' rtl/mc_arbiter.v > $F/arb.v
sed 's/^    output reg \[31:0\] rdata$/    output reg [31:0] rdata, output f_mbusy, output [15:0] f_mcnt/; s/^endmodule/assign f_mbusy = busy; assign f_mcnt = cnt;\nendmodule/' rtl/shared_mem.v > $F/mem.v
sed 's/^    output reg        running$/    output reg running, output [31:0] f_stalls, output [31:0] f_credit, output [3:0] f_cfg/; s/^endmodule/assign f_stalls = stalls; assign f_credit = credit; assign f_cfg = cfg;\nendmodule/' rtl/budget_monitor.v > $F/mon.v
grep -q f_pend $F/arb.v && grep -q f_mcnt $F/mem.v && grep -q f_credit $F/mon.v || { echo "CHECK FAIL: sources changed"; exit 1; }
sed -e 's/ \.budget_left());/ .budget_left(), .f_busy(f_busy__C), .f_owner(f_own__C), .f_rsv(f_rsv__C), .f_mode(f_mode__C), .f_pend(f_pend__C));/; s/ \.rdata());$/ .rdata(), .f_mbusy(f_m__C), .f_mcnt(f_cnt__C));/; s/\.running(running));/.running(running), .f_stalls(f_stalls), .f_credit(f_credit), .f_cfg(f_cfg));/' formal/single_la.v |
  awk '/mc_arbiter #.*A\(/{c="A"} /mc_arbiter #.*B\(/{c="B"} /memA\(/{c="A"} /memB\(/{c="B"} {gsub(/__C/,c); print}' |
  sed 's/^    wire mA, mB, aA, aB;/    wire mA, mB, aA, aB;/; s/^    wire \[N-1:0\] gA, gB, kA, kB;/    wire [N-1:0] gA, gB, kA, kB; wire f_busyA, f_busyB, f_rsvA, f_rsvB, f_modeA, f_modeB, f_pendA, f_pendB, f_mA, f_mB; wire [7:0] f_ownA, f_ownB; wire [15:0] f_cntA, f_cntB; wire [31:0] f_stalls, f_credit; wire [3:0] f_cfg;/' > $F/top.v
prove() {   # LAT MODE define
    G=$F/log_$1_$2_$3.txt
    timeout 300 yosys -q -l $G -p "read_verilog -sv -formal ${3:+-D$3} $F/top.v $F/arb.v $F/mem.v $F/mon.v; chparam -set LAT $1 -set MODE $2 single_la; hierarchy -top single_la; proc; flatten; opt; memory; opt; sat -tempinduct -prove-asserts -set-assumes -seq 1 -maxsteps 40 single_la" > /dev/null 2>&1
    if grep -q "ERROR" $G; then echo error
    elif grep -q "Induction step proven: SUCCESS" $G; then echo proven
    elif grep -q "model found for base case: FAIL" $G; then echo refuted
    else echo open; fi
}
line() { r=$(prove $1 $2 $3); w=proven; [ -n "$3" ] && w=refuted; k=ok; [ $r = $w ] || k=BAD
    echo "L=$1 mode=$2 ${3:-design}: $r $k"; }
export F; export -f prove line
M0="0: 0:COVER 0:MUT_WINDOW 0:MUT_NOBLOCK"; M1="1: 1:COVER 1:MUT_WINDOW 1:MUT_BOUND 1:MUT_MARGIN"; M2="2: 2:COVER 2:MUT_WINDOW 2:MUT_BOUND"
O=results/formal_single.txt
for L in ${*:-2 4 8 16}; do for m in $M0 $M1 $M2; do echo "$L" ${m/:/ }; done; done |
  xargs -P ${JOBS:-3} -L 1 bash -c 'line "$@"' _ | sort -V > $O
cat $O
if grep -q BAD $O || [ $(wc -l < $O) -ne $(( $(set -- ${*:-2 4 8 16}; echo $#) * 13 )) ]; then echo "CHECK FAIL" | tee -a $O; exit 1; else echo "CHECK OK" | tee -a $O; fi
