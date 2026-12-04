#!/bin/bash
# run_qemu.sh - Boot one kernel variant under QEMU, run the page-fault stress
# test inside the guest, and collect the per-fault latency CSV on the host.
#
# Usage: ./scripts/run_qemu.sh <variant>
#   variant: buddy_4k | buddy_thp | revelator_4k | revelator_thp | spot_4k | spot_thp
#
# Output: $WORKDIR/results/<variant>.csv   (written by the guest over 9p)
#         $WORKDIR/out/logs/qemu_<variant>.log
#
# Environment: QEMU_MEM_MB (default 2048), QEMU_SMP (default 2),
#              QEMU (default qemu-system-x86_64),
#              QEMU_EXTRA_ARGS (extra QEMU options, e.g. "-mem-prealloc")

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

VARIANT="${1:-}"
if ! is_valid_variant "$VARIANT"; then
    echo "Usage: $0 <variant>   (one of: $ALL_VARIANTS)" >&2
    exit 1
fi

QEMU="${QEMU:-qemu-system-x86_64}"
QEMU_MEM_MB="${QEMU_MEM_MB:-2048}"
QEMU_SMP="${QEMU_SMP:-2}"

BZIMAGE="$OUT_DIR/bzImage-$VARIANT"
INITRD="$OUT_DIR/initramfs.cpio.gz"
THP_POLICY="$(thp_policy_for "$VARIANT")"
OUTFILE="$VARIANT.csv"
LOG="$OUT_DIR/logs/qemu_$VARIANT.log"

if [ ! -f "$BZIMAGE" ]; then
    echo "ERROR: $BZIMAGE not found. Run ./scripts/build_kernels.sh $VARIANT first." >&2
    exit 1
fi
if [ ! -f "$INITRD" ]; then
    echo "ERROR: $INITRD not found. Run ./scripts/build_initramfs.sh first." >&2
    exit 1
fi

mkdir -p "$RESULTS_DIR" "$OUT_DIR/logs"
rm -f "$RESULTS_DIR/$OUTFILE"

# Use KVM when available; fall back to (much slower) TCG emulation otherwise.
KVM_ARGS=()
if [ -w /dev/kvm ]; then
    KVM_ARGS=(-enable-kvm -cpu host)
    ACCEL=KVM
else
    ACCEL="TCG (KVM not accessible - latencies will not be representative)"
fi

echo "Starting QEMU [variant=$VARIANT]"
echo "  kernel : $BZIMAGE"
echo "  initrd : $INITRD"
echo "  accel  : $ACCEL"
echo "  output : $RESULTS_DIR/$OUTFILE"
echo "  log    : $LOG"

"$QEMU" \
    "${KVM_ARGS[@]}" \
    -kernel "$BZIMAGE" \
    -initrd "$INITRD" \
    -append "console=ttyS0 earlyprintk=serial panic=-1 transparent_hugepage=${THP_POLICY} revelator_out=${OUTFILE} quiet" \
    -nographic \
    -m "$QEMU_MEM_MB" \
    -smp "$QEMU_SMP" \
    -no-reboot \
    -virtfs "local,path=$RESULTS_DIR,mount_tag=hostresults,security_model=none,id=hostresults" \
    ${QEMU_EXTRA_ARGS:-} \
    < /dev/null 2>&1 | tee "$LOG"

echo ""
echo "QEMU finished [variant=$VARIANT]."
if grep -q "KERNEL PROBLEMS DETECTED" "$LOG"; then
    echo "WARNING: the guest kernel reported a BUG/WARNING during this run; see $LOG." >&2
    echo "         Treat this run's results as invalid and repeat it." >&2
fi
if [ -f "$RESULTS_DIR/$OUTFILE" ]; then
    echo "CSV produced: $RESULTS_DIR/$OUTFILE ($(wc -l < "$RESULTS_DIR/$OUTFILE") lines incl. header)"
else
    echo "ERROR: $RESULTS_DIR/$OUTFILE was not created. Check $LOG." >&2
    exit 1
fi
