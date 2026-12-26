#!/bin/sh
# rebuild the fault-injection builds (<name>_tickE; IBEX=1: <name>_tickvE) with the current wrap.c, then
# rerun the check. Needs build/vl_irq/lat8/tb (IBEX=1: build/vl_ibex/lat8/tb).
set -e
[ "$IBEX" = 1 ] && { export TACLE_TICK_VEC=1; V=v; T=ibex_; }
TACLE_TICK=10000 TACLE_TICK_EARLY=1 python3 scripts/tacle_build.py ${TACLE:-../tacle-bench} \
    recursion fac adpcm_dec ndes huff_enc sha md5 bitcount > build/build_tick${V}E.log
python3 scripts/la_irq_mutants.py > build/${T}la_irq_mut.log 2>&1
cat build/${T}la_irq_mut.log
