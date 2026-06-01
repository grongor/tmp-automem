#!/usr/bin/env bash
#
# Build the balloon image and run it under a Docker memory limit so you can
# watch how automemlimit (GOMEMLIMIT) changes the outcome.
#
# Usage:
#   ./run.sh [MEM_LIMIT] [MODE]
#
#   MEM_LIMIT   docker memory limit, e.g. 2g, 1536m, 512m     (default: 2g)
#                 use "none" to run WITHOUT a cgroup limit, which makes the
#                 cgroup provider fail and lets the experimental SYSTEM FALLBACK
#                 engage (GOMEMLIMIT derived from total host memory instead).
#   MODE        on | off | <ratio>                            (default: on)
#                 on    -> AUTOMEMLIMIT=0.9  (library active)
#                 off   -> AUTOMEMLIMIT=off  (library disabled; baseline)
#                 0.75  -> AUTOMEMLIMIT=0.75 (custom ratio)
#
# Knobs (override via environment):
#   AUTOMEMLIMIT_EXPERIMENT   "system" enables system-memory fallback  (default: system)
#                             set empty (AUTOMEMLIMIT_EXPERIMENT= ) to disable it
#   LIVE_MB           persistent live heap in MiB     (default: 60% of MEM_LIMIT)
#   CHUNK_MB          churn allocation size in MiB     (default: 4)
#   RATE_MB_PER_SEC   garbage allocation rate          (default: 100)
#   RUN_SECONDS       run time before a clean exit     (default: 30)
#
# Examples:
#   ./run.sh                 # 2g limit, library ON  -> survives (cgroup limit used)
#   ./run.sh 2g off          # 2g limit, library OFF -> OOM (exit 137)
#   ./run.sh none on         # NO cgroup limit -> watch the system fallback engage
#   AUTOMEMLIMIT_EXPERIMENT= ./run.sh none on   # fallback OFF -> no limit found
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="automemlimit-test"

MEM_LIMIT="${1:-2g}"
MODE="${2:-on}"

# Experimental system-memory fallback. Default ON ("system"); set the env var to
# empty to turn it off. (${VAR-default} keeps an explicit empty value.)
AUTOMEMLIMIT_EXPERIMENT="${AUTOMEMLIMIT_EXPERIMENT-system}"

# --- parse "2g"/"1536m"/"536870912" into MiB -------------------------------
parse_mib() {
  local v="${1,,}" num unit
  num="${v//[a-z]/}"
  unit="${v//[0-9.]/}"
  case "$unit" in
    g|gb) awk "BEGIN{printf \"%d\", $num*1024}" ;;
    m|mb) awk "BEGIN{printf \"%d\", $num}" ;;
    k|kb) awk "BEGIN{printf \"%d\", $num/1024}" ;;
    ''|b) awk "BEGIN{printf \"%d\", $num/1048576}" ;;
    *) echo "unknown memory unit in '$1'" >&2; exit 1 ;;
  esac
}

# --- build docker memory args + scale workload to the limit ----------------
MEM_ARGS=()
if [[ "$MEM_LIMIT" == "none" || "$MEM_LIMIT" == "unlimited" ]]; then
  LIMIT_MIB=0
  LIVE_MB="${LIVE_MB:-1228}"
  LIMIT_DESC="none (no cgroup limit -> system-fallback territory)"
else
  LIMIT_MIB="$(parse_mib "$MEM_LIMIT")"
  MEM_ARGS=(--memory="$MEM_LIMIT" --memory-swap="$MEM_LIMIT")  # swap disabled -> clean OOM
  LIVE_MB="${LIVE_MB:-$(( LIMIT_MIB * 60 / 100 ))}"
  LIMIT_DESC="$MEM_LIMIT (${LIMIT_MIB}MiB, swap disabled)"
fi

# --- translate MODE into the AUTOMEMLIMIT value ----------------------------
case "$MODE" in
  on)  AUTOMEMLIMIT_VAL="0.9" ;;
  off) AUTOMEMLIMIT_VAL="off" ;;
  *)   AUTOMEMLIMIT_VAL="$MODE" ;;  # assume a ratio like 0.75
esac

CHUNK_MB="${CHUNK_MB:-4}"
RATE_MB_PER_SEC="${RATE_MB_PER_SEC:-100}"
RUN_SECONDS="${RUN_SECONDS:-30}"

# Only pass the experiment env var if non-empty.
EXP_ARGS=()
if [[ -n "$AUTOMEMLIMIT_EXPERIMENT" ]]; then
  EXP_ARGS=(-e AUTOMEMLIMIT_EXPERIMENT="$AUTOMEMLIMIT_EXPERIMENT")
fi

echo "==> building image '$IMAGE'"
docker build -q -t "$IMAGE" "$SCRIPT_DIR" >/dev/null

echo "==> running: limit=$LIMIT_DESC"
echo "             AUTOMEMLIMIT=$AUTOMEMLIMIT_VAL  AUTOMEMLIMIT_EXPERIMENT='${AUTOMEMLIMIT_EXPERIMENT}'  LIVE_MB=$LIVE_MB"
echo "-----------------------------------------------------------------------"

set +e
docker run --rm \
  "${MEM_ARGS[@]}" \
  -e AUTOMEMLIMIT="$AUTOMEMLIMIT_VAL" \
  "${EXP_ARGS[@]}" \
  -e LIVE_MB="$LIVE_MB" \
  -e CHUNK_MB="$CHUNK_MB" \
  -e RATE_MB_PER_SEC="$RATE_MB_PER_SEC" \
  -e RUN_SECONDS="$RUN_SECONDS" \
  "$IMAGE"
code=$?
set -e

echo "-----------------------------------------------------------------------"
case "$code" in
  0)   echo "==> exit 0   : process finished cleanly (no OOM)." ;;
  137) echo "==> exit 137 : SIGKILL -- almost certainly an OOM kill by the cgroup." ;;
  *)   echo "==> exit $code" ;;
esac
exit "$code"
