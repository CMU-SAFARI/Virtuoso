# common.sh - shared settings for the Revelator Linux prototype scripts.
# Sourced by the other scripts; not meant to be executed directly.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Everything that is generated (kernel tree, kernel images, initramfs, logs,
# result CSVs) lives under WORKDIR. It defaults to the repository root; point
# it at a fast local disk if the repository sits on a network file system.
WORKDIR="${REVELATOR_WORKDIR:-$REPO_ROOT}"

KERNEL_VERSION="6.10.8"
KERNEL_TARBALL="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v6.x/${KERNEL_TARBALL}"
KERNEL_SHA256="c0923235779d4606bba87f72b6fe11f796e9e40c1ca9f4d5dbe04cd47ee3c595"

KSRC="${KSRC:-$WORKDIR/linux-${KERNEL_VERSION}}"
OUT_DIR="$WORKDIR/out"
RESULTS_DIR="$WORKDIR/results"

# Kernel variants: <name> -> allocator / THP policy.
ALL_VARIANTS="buddy_4k buddy_thp revelator_4k revelator_thp spot_4k spot_thp"

# thp_policy_for <variant>: prints the transparent_hugepage= boot value.
thp_policy_for() {
    case "$1" in
        *_thp) echo always ;;
        *_4k)  echo never ;;
        *)     return 1 ;;
    esac
}

is_valid_variant() {
    local v
    for v in $ALL_VARIANTS; do
        [ "$v" = "$1" ] && return 0
    done
    return 1
}
