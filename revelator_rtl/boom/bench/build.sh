#!/bin/bash
# Build pool images (host-side "OS": page tables + data placement) and per-kernel ELFs.
#   usage: bench/build.sh [utilisations...]        (default: 20)
#   env:   CHIPYARD  Chipyard checkout with the RISC-V toolchain (required)
#          IMG       output directory; each utilisation needs ~14 GB (default: ../build/img)
#          NPAGES, SPAN_LOG2, NACC   dataset size, log2 of the VA span in pages, accesses per run
set -e
SRC=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SRC/../.." && pwd)
CY=${CHIPYARD:?set CHIPYARD to the Chipyard checkout}
RT=$CY/toolchains/riscv-tools/riscv-tests
GCC=${RISCV_GCC:-$CY/.conda-env/riscv-tools/bin/riscv64-unknown-elf-gcc}
IMG=${IMG:-$ROOT/build/img}
NPAGES=${NPAGES:-49152}
SPAN_LOG2=${SPAN_LOG2:-21}
NACC=${NACC:-4000}
UTILS=${@:-20}
# -fno-tree-loop-distribute-patterns: GCC otherwise turns the memset loop in syscalls.c into a recursive memset call
CFLAGS="-mcmodel=medany -static -std=gnu99 -O2 -fno-common -fno-builtin-printf -w -fno-tree-loop-distribute-patterns
        -march=rv64gc -mabi=lp64d -I$RT/env -I$RT/benchmarks/common -DNPAGES=$NPAGES -DSPAN_LOG2=$SPAN_LOG2 -DNACC=$NACC"
mkdir -p $IMG
cd $IMG

# linker script = riscv-tests test.ld + the pool section at its physical address
python3 -c "import sys; s=open(sys.argv[1]).read().rstrip(); assert s.endswith('}'); open('big.ld','w').write(s[:-1] + '  .pool 0xC0000000 : { KEEP(*(.pool)) }\n}\n')" $RT/benchmarks/common/test.ld

image() {  # alloc(base|rev) util
  local name=pool_$1_u$2 h=1
  [ $1 = base ] && h=0
  python3 $SRC/mkimg.py --out $name --hash-alloc $h --util $2 --npages $NPAGES --span-log2 $SPAN_LOG2 > $name.stats
  printf '.section .pool,"aw",@progbits\n.incbin "%s.bin"\n' $name > $name.S
  $GCC -march=rv64gc -mabi=lp64d -c $name.S -o $name.o
}
kernel() {  # alloc util name bench chains
  $GCC $CFLAGS -DBENCH=$4 -DCHAINS=$5 -o $3_$1_u$2.riscv $SRC/kern.c pool_$1_u$2.o \
    $RT/benchmarks/common/crt.S $RT/benchmarks/common/syscalls.c \
    -static -nostdlib -nostartfiles -lm -lgcc -T big.ld -Wl,--no-warn-rwx-segments
}
for u in $UTILS; do
  for al in base rev; do image $al $u & done
done
wait
for u in $UTILS; do
  for al in base rev; do
    for k in gups:gups:1 update:update:1 hashjoin:hashjoin:1 \
             chase1:chase:1 chase2:chase:2 chase4:chase:4; do
      IFS=: read name bench chains <<< "$k"
      kernel $al $u $name $bench $chains &
    done
    wait
  done
done
ls $IMG/*.riscv | wc -l
cat $IMG/*.stats
