#!/bin/bash
# setup_kernel.sh - Download Linux 6.10.8 from kernel.org, verify it, and apply
# the Revelator patch. The patched tree ends up in $WORKDIR/linux-6.10.8.
#
# Usage: ./scripts/setup_kernel.sh

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

PATCH="$REPO_ROOT/patches/0001-mm-revelator-and-spot-anonymous-page-placement.patch"

if [ -e "$KSRC" ]; then
    echo "ERROR: $KSRC already exists. Remove it first to start from a clean tree." >&2
    exit 1
fi

mkdir -p "$WORKDIR"
cd "$WORKDIR"

if [ ! -f "$KERNEL_TARBALL" ]; then
    echo "Downloading $KERNEL_URL ..."
    curl -fL --progress-bar -o "$KERNEL_TARBALL.part" "$KERNEL_URL"
    mv "$KERNEL_TARBALL.part" "$KERNEL_TARBALL"
fi

echo "Verifying checksum ..."
echo "$KERNEL_SHA256  $KERNEL_TARBALL" | sha256sum -c -

echo "Extracting ..."
mkdir -p "$(dirname "$KSRC")"
tar -xf "$KERNEL_TARBALL" -C "$(dirname "$KSRC")"
if [ "$(dirname "$KSRC")/linux-${KERNEL_VERSION}" != "$KSRC" ]; then
    mv "$(dirname "$KSRC")/linux-${KERNEL_VERSION}" "$KSRC"
fi

echo "Applying $(basename "$PATCH") ..."
patch -d "$KSRC" -p1 --no-backup-if-mismatch < "$PATCH"

echo ""
echo "Patched kernel tree ready: $KSRC"
