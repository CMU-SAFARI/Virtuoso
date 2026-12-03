#!/bin/bash
# Apply the Revelator changes to a Chipyard 1.13.0 checkout whose submodules are initialised.
#   usage: boom/patches/apply.sh /path/to/chipyard
# Pinned upstream commits the patches were generated against:
#   chipyard      69eba860a352343e4ac6b6df0f3638a79a86ec78  (tag 1.13.0)
#   boom          d2a64f7ca9fd914d9c686cb23edcd32d3465a02e  (generators/boom)
#   rocket-chip   72690b07c0939a58670418b97e5442835b2049b5  (generators/rocket-chip)
set -e
P=$(cd "$(dirname "$0")" && pwd)
CY=${1:?usage: apply.sh /path/to/chipyard}
check() {  # dir expected-commit
  local have=$(git -C "$1" rev-parse HEAD)
  [ "$have" = "$2" ] || echo "warning: $1 is at $have, patches were made against $2"
}
check "$CY" 69eba860a352343e4ac6b6df0f3638a79a86ec78
check "$CY/generators/boom" d2a64f7ca9fd914d9c686cb23edcd32d3465a02e
check "$CY/generators/rocket-chip" 72690b07c0939a58670418b97e5442835b2049b5
git -C "$CY/generators/boom"        apply "$P/boom.patch"
git -C "$CY/generators/rocket-chip" apply "$P/rocket-chip.patch"
git -C "$CY"                        apply "$P/chipyard.patch"
echo "patched. build with: cd $CY/sims/verilator && make CONFIG=RevelatorMegaBoomV3Config VERILATOR_THREADS=1 -j16"
