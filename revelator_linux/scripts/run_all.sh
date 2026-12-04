#!/bin/bash
# run_all.sh - Full pipeline: fetch + patch the kernel (if needed), build the
# initramfs and all six kernel variants, run each one under QEMU, and plot the
# anonymous-fault latency CDFs.
#
# Usage: ./scripts/run_all.sh

set -euo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPTS/common.sh"

step() {
    echo ""
    echo "================================================================"
    echo "  $*"
    echo "================================================================"
}

if [ ! -d "$KSRC" ]; then
    step "Fetch and patch Linux $KERNEL_VERSION"
    "$SCRIPTS/setup_kernel.sh"
fi

step "Build initramfs"
"$SCRIPTS/build_initramfs.sh"

step "Build all kernel variants"
"$SCRIPTS/build_kernels.sh"

for v in $ALL_VARIANTS; do
    step "Run QEMU: $v"
    "$SCRIPTS/run_qemu.sh" "$v"
done

step "Results"
for v in $ALL_VARIANTS; do
    f="$RESULTS_DIR/$v.csv"
    if [ -f "$f" ]; then
        echo "  $f  ($(wc -l < "$f") lines)"
    else
        echo "  MISSING: $f" >&2
    fi
done

step "Plot latency CDFs"
if command -v python3 >/dev/null 2>&1; then
    python3 "$SCRIPTS/plot_latency_cdf.py" "$RESULTS_DIR" \
        || echo "WARNING: plotting failed (needs numpy, pandas, matplotlib)." >&2
else
    echo "WARNING: python3 not found; plots not generated." >&2
fi
