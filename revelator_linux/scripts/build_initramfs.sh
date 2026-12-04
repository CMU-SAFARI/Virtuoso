#!/bin/bash
# build_initramfs.sh - Build the guest initramfs: a static busybox, the two
# workload binaries and the init script.
#
# Usage: ./scripts/build_initramfs.sh
#
# Needs a *statically linked* busybox on the host (Debian/Ubuntu: package
# "busybox-static"). Set BUSYBOX=/path/to/busybox to use a specific binary.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

BUSYBOX="${BUSYBOX:-$(command -v busybox || true)}"
CC="${CC:-gcc}"
STAGE="$OUT_DIR/initramfs-root"
IMAGE="$OUT_DIR/initramfs.cpio.gz"

if [ -z "$BUSYBOX" ] || [ ! -x "$BUSYBOX" ]; then
    echo "ERROR: busybox not found. Install busybox-static or set BUSYBOX=." >&2
    exit 1
fi
if ! file -L "$BUSYBOX" | grep -q "statically linked"; then
    echo "ERROR: $BUSYBOX is not statically linked (install busybox-static)." >&2
    exit 1
fi

rm -rf "$STAGE"
mkdir -p "$STAGE"/{bin,sbin,dev,etc,mnt,proc,sys,tmp}

# busybox plus one symlink per applet
cp -L "$BUSYBOX" "$STAGE/bin/busybox"
for applet in $("$STAGE/bin/busybox" --list); do
    [ "$applet" = busybox ] || ln -sf busybox "$STAGE/bin/$applet"
done

# Workloads. The kernel-side fault logger only records faults of a task named
# "stress_test", so that binary name must not change.
echo "Compiling workloads ..."
"$CC" -static -O2 -o "$STAGE/bin/stress_test" "$REPO_ROOT/workloads/stress_test.c"
"$CC" -static -O2 -o "$STAGE/bin/frag_daemon" "$REPO_ROOT/workloads/frag_daemon.c"

install -m 0755 "$REPO_ROOT/initramfs/init" "$STAGE/init"

echo "Packing $IMAGE ..."
(cd "$STAGE" && find . | sort | cpio --quiet -H newc -o) | gzip -9 > "$IMAGE"
echo "Done: $IMAGE ($(du -sh "$IMAGE" | cut -f1))"
