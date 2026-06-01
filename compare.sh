#!/usr/bin/env bash
#
# Run the same workload twice -- once with the library OFF (baseline) and once
# with it ON -- so you can compare the outcomes side by side.
#
# Usage: ./compare.sh [MEM_LIMIT]   (default: 2g)
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MEM_LIMIT="${1:-2g}"

echo "###########################################################################"
echo "# 1/2  AUTOMEMLIMIT=off  (baseline -- expect an OOM kill / exit 137)"
echo "###########################################################################"
"$SCRIPT_DIR/run.sh" "$MEM_LIMIT" off
off_code=$?

echo
echo "###########################################################################"
echo "# 2/2  AUTOMEMLIMIT=0.9  (library active -- expect it to survive / exit 0)"
echo "###########################################################################"
"$SCRIPT_DIR/run.sh" "$MEM_LIMIT" on
on_code=$?

echo
echo "==> summary at limit=$MEM_LIMIT :  OFF exit=$off_code   ON exit=$on_code"
