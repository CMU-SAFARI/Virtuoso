#!/bin/bash
# build_kernels.sh - Build the kernel variants from the one patched source tree.
#
# Usage: ./scripts/build_kernels.sh [variant ...]      (default: all six)
#
# Variants:
#   buddy_4k      - stock buddy allocator, THP compiled out
#   buddy_thp     - stock buddy allocator, THP always
#   revelator_4k  - Revelator hash-based placement, THP compiled out
#   revelator_thp - Revelator hash-based placement (2 MB + 4 KB), THP always
#   spot_4k       - SpOT contiguity-aware placement, THP compiled out
#   spot_thp      - SpOT contiguity-aware placement, THP always
#
# Environment:
#   REVELATOR_NR_HASHES - hash candidates probed per allocation in the
#                         revelator_* variants (1-8, default 1)
#   JOBS                - parallel make jobs (default: number of CPUs)
#
# Each variant is built out of tree in $KSRC/build-<variant>, so the builds
# never clobber each other. Images are copied to $WORKDIR/out/bzImage-<variant>.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

BASE_CONFIG="$REPO_ROOT/configs/base.config"
JOBS="${JOBS:-$(nproc)}"
NR_HASHES="${REVELATOR_NR_HASHES:-1}"

if [ ! -f "$KSRC/mm/city.c" ]; then
    echo "ERROR: no patched kernel tree at $KSRC. Run ./scripts/setup_kernel.sh first." >&2
    exit 1
fi

VARIANTS="${*:-$ALL_VARIANTS}"
for v in $VARIANTS; do
    if ! is_valid_variant "$v"; then
        echo "ERROR: unknown variant '$v'. Valid: $ALL_VARIANTS" >&2
        exit 1
    fi
done

cfg() { "$KSRC/scripts/config" --file "$1/.config" "${@:2}"; }

configure_variant() {
    local variant="$1" bdir="$KSRC/build-$1"

    mkdir -p "$bdir"
    cp "$BASE_CONFIG" "$bdir/.config"

    case "$variant" in
        buddy_*)     cfg "$bdir" --disable REVELATOR_ALLOC --disable SPOT_ALLOC ;;
        revelator_*) cfg "$bdir" --enable  REVELATOR_ALLOC --disable SPOT_ALLOC \
                                 --set-val REVELATOR_NR_HASHES "$NR_HASHES" ;;
        spot_*)      cfg "$bdir" --disable REVELATOR_ALLOC --enable  SPOT_ALLOC ;;
    esac

    case "$variant" in
        *_thp) cfg "$bdir" --enable TRANSPARENT_HUGEPAGE \
                           --enable TRANSPARENT_HUGEPAGE_ALWAYS \
                           --disable TRANSPARENT_HUGEPAGE_MADVISE ;;
        *_4k)  cfg "$bdir" --disable TRANSPARENT_HUGEPAGE ;;
    esac

    # Resolve dependencies of the options toggled above.
    make -C "$KSRC" O="$bdir" olddefconfig LOCALVERSION="" >/dev/null
}

mkdir -p "$OUT_DIR"

for v in $VARIANTS; do
    echo ""
    echo "============================================================"
    echo "  Building: $v"
    echo "============================================================"
    configure_variant "$v"
    make -C "$KSRC" O="$KSRC/build-$v" bzImage LOCALVERSION="" -j"$JOBS"
    cp "$KSRC/build-$v/arch/x86/boot/bzImage" "$OUT_DIR/bzImage-$v"
    echo "  -> $OUT_DIR/bzImage-$v"
done

echo ""
echo "Built: $VARIANTS"
