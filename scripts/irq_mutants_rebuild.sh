#!/bin/sh
# rebuild the fault-injection builds (<name>_tickE) with the current wrap.c, then rerun the check
set -e
TACLE_TICK=10000 TACLE_TICK_EARLY=1 python3 scripts/tacle_build.py ${TACLE:-../tacle-bench} \
    recursion fac adpcm_dec ndes huff_enc sha md5 bitcount > build/build_tickE.log
python3 scripts/la_irq_mutants.py > build/la_irq_mut.log 2>&1
cat build/la_irq_mut.log
