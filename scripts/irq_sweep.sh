#!/bin/sh
# irq_sweep.sh -- interrupt load sweep (L = 4): tick period x handler weight.
#   light: the RTOS-like tick handler (re-arm + tick count, ~25 instructions)
#   heavy: ADC/motor-control-like (16 shared samples, filter, 4 shared outputs, ~90)
# periods 10000 / 2000 / 500 cycles. Programs with C0 < 10 M cycles (46 of 54).
# Each variant -> results/tacle_irq_t<P>[H].csv  (the 10000/light case is _tick)
# IBEX=1: the Ibex SoC (build/vl_ibex/lat4/tb), vectored builds _tv<P>[H], the
# heavy handler at the three periods -> results/ibex_tacle_irq_tv<P>H.csv
set -e
TACLE=${TACLE:-../tacle-bench}
NAMES=$(python3 -c "
import csv
print(' '.join(r['name'] for r in csv.DictReader(open('results/tacle_alone.csv')) if r['ok']=='1' and int(r['c0']) < 10_000_000))")
if [ "$IBEX" = 1 ]; then
    VARIANTS="10000 H|2000 H|500 H"; T=_tv; export TACLE_TICK_VEC=1 TACLE_SIM=build/vl_ibex/lat4/tb TACLE_TAG=ibex_
else
    VARIANTS="2000 |500 |10000 H|2000 H|500 H"; T=_t
fi
IFS="|"
for v in $VARIANTS; do
    unset IFS
    P=${v% *}; H=${v#* }
    SFX=$T$P$H
    if [ -n "$H" ]; then HV=1; else HV=; fi
    TACLE_TICK=$P TACLE_TICK_HEAVY=$HV TACLE_SFX=$SFX python3 scripts/tacle_build.py $TACLE $NAMES > build/build$SFX.log
    TACLE_IRQ_FAST=1 TACLE_TICK=$P TACLE_VAR=$SFX python3 scripts/tacle_run.py irq > build/tacle_irq$SFX.log 2>&1
    tail -1 build/tacle_irq$SFX.log
done
