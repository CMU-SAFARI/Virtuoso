#!/bin/bash
# Run the BOOM experiment matrix: one Verilator process per configuration, all in parallel.
# Runs whose log already exists in boom/logs are skipped, so the script is resumable.
#   env: CHIPYARD (required: patched Chipyard checkout), IMG (default ../build/img), MAXCYC
#
# Label = <kernel>_u<utilisation>_w<walkers>_<variant>; w0 = BOOM's stock shared walker.
#   base    conventional allocator, engine off
#   l1      hash allocator, early data+PTE speculation through the L1 miss slots, filter threshold 16/256
#   l2      as l1 but speculative fetches go straight to the L2
#   l2data / l2pte / l2t1   data only / PTE only / tier 1 only
#   l2f     l2 with the speculation-degree filter at 64/256 (25%), the default
#   l2f32 / l2f128          filter threshold sweep
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
V=${CHIPYARD:?set CHIPYARD to the patched Chipyard checkout}/sims/verilator
S=${IMG:-$ROOT/build/img}
P=$V/simulator-chipyard.harness-RevelatorMegaBoomV3Config             # walker pool
F=$V/simulator-chipyard.harness-RevelatorStockWalkerMegaBoomV3Config  # stock walker
OUT=$HERE/logs
MAXCYC=${MAXCYC:-200000000}
mkdir -p $OUT; cd $V
run() {  # sim label elf plusargs...
  local sim=$1 label=$2 bin=$3; shift 3
  [ -f $OUT/$label.log ] && return
  [ -x $sim ] || { echo "skip $label: $(basename $sim) not built"; return; }
  ( $sim +permissive +loadmem=$bin +max-cycles=$MAXCYC "$@" +permissive-off $bin 2>&1 \
      | sed "s#$ROOT/##g" > $OUT/$label.log
    echo "exit=${PIPESTATUS[0]}" >> $OUT/$label.log ) &
}
K="gups update hashjoin chase1 chase2 chase4"
E="+revelator_en=3 +revelator_early=1"
T16="+revelator_thresh=16"
for k in $K; do
  run $F ${k}_u20_w0_base $S/${k}_base_u20.riscv +revelator_en=0
  run $F ${k}_u20_w0_l1   $S/${k}_rev_u20.riscv  $E $T16
  for w in 1 2 4 8; do
    run $P ${k}_u20_w${w}_base $S/${k}_base_u20.riscv +walkers=$w +revelator_en=0
    run $P ${k}_u20_w${w}_l1   $S/${k}_rev_u20.riscv  +walkers=$w $E $T16
    run $P ${k}_u20_w${w}_l2   $S/${k}_rev_u20.riscv  +walkers=$w $E $T16 +revelator_l2=1
    run $P ${k}_u20_w${w}_l2f  $S/${k}_rev_u20.riscv  +walkers=$w $E +revelator_l2=1
  done
  run $P ${k}_u20_w4_l2data $S/${k}_rev_u20.riscv +walkers=4 +revelator_en=1 +revelator_early=1 $T16 +revelator_l2=1
  run $P ${k}_u20_w4_l2pte  $S/${k}_rev_u20.riscv +walkers=4 +revelator_en=2 +revelator_early=1 $T16 +revelator_l2=1
  run $P ${k}_u20_w4_l2t1   $S/${k}_rev_u20.riscv +walkers=4 $E $T16 +revelator_l2=1 +revelator_tiers=1
  run $P ${k}_u20_w4_l2f32  $S/${k}_rev_u20.riscv +walkers=4 $E +revelator_l2=1 +revelator_thresh=32
  run $P ${k}_u20_w4_l2f128 $S/${k}_rev_u20.riscv +walkers=4 $E +revelator_l2=1 +revelator_thresh=128
  for u in 0 50; do
    run $P ${k}_u${u}_w4_base $S/${k}_base_u${u}.riscv +walkers=4 +revelator_en=0
    run $P ${k}_u${u}_w4_l2   $S/${k}_rev_u${u}.riscv  +walkers=4 $E $T16 +revelator_l2=1
    run $P ${k}_u${u}_w4_l2f  $S/${k}_rev_u${u}.riscv  +walkers=4 $E +revelator_l2=1
  done
done
wait
