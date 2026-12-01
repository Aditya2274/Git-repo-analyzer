#!/usr/bin/env bash
# ==============================================================================
# Script: check_mem_available.sh
# Purpose: Read-only Nagios/NRPE memory check based on the kernel's MemAvailable
#          estimate (/proc/meminfo). Thresholds are in MiB of MemAvailable; the
#          fleet baseline is ADR 005 (minimum host MemAvailable >= 300 MB).
# Usage:   check_mem_available.sh -w <warn_MiB> -c <crit_MiB>   (crit < warn)
# Exit:    0 OK | 1 WARNING | 2 CRITICAL | 3 UNKNOWN (Nagios plugin convention)
# Test hook: MEMINFO_FILE overrides /proc/meminfo (used only by the module test suite).
# ==============================================================================
set -u

WARN=""
CRIT=""
MEMINFO_FILE="${MEMINFO_FILE:-/proc/meminfo}"

usage() {
  echo "MEMORY UNKNOWN - usage: $0 -w <warn_MiB> -c <crit_MiB> (crit < warn)"
  exit 3
}

while getopts ":w:c:" opt; do
  case "$opt" in
    w) WARN="$OPTARG" ;;
    c) CRIT="$OPTARG" ;;
    *) usage ;;
  esac
done

[[ "$WARN" =~ ^[0-9]+$ && "$CRIT" =~ ^[0-9]+$ ]] || usage
(( CRIT < WARN )) || usage

if [[ ! -r "$MEMINFO_FILE" ]]; then
  echo "MEMORY UNKNOWN - cannot read ${MEMINFO_FILE}"
  exit 3
fi

AVAIL_KB="$(awk '/^MemAvailable:/ {print $2; exit}' "$MEMINFO_FILE")"
TOTAL_KB="$(awk '/^MemTotal:/ {print $2; exit}' "$MEMINFO_FILE")"
if ! [[ "$AVAIL_KB" =~ ^[0-9]+$ && "$TOTAL_KB" =~ ^[0-9]+$ ]] || (( TOTAL_KB == 0 )); then
  echo "MEMORY UNKNOWN - MemAvailable/MemTotal not found in ${MEMINFO_FILE}"
  exit 3
fi

AVAIL_MB=$(( AVAIL_KB / 1024 ))
TOTAL_MB=$(( TOTAL_KB / 1024 ))
PCT=$(( AVAIL_KB * 100 / TOTAL_KB ))
PERF="mem_available=${AVAIL_MB}MB;${WARN};${CRIT};0;${TOTAL_MB}"

if (( AVAIL_MB < CRIT )); then
  echo "MEMORY CRITICAL - ${AVAIL_MB} MiB available of ${TOTAL_MB} MiB (${PCT}%), critical below ${CRIT} MiB | ${PERF}"
  exit 2
elif (( AVAIL_MB < WARN )); then
  echo "MEMORY WARNING - ${AVAIL_MB} MiB available of ${TOTAL_MB} MiB (${PCT}%), warning below ${WARN} MiB | ${PERF}"
  exit 1
fi
echo "MEMORY OK - ${AVAIL_MB} MiB available of ${TOTAL_MB} MiB (${PCT}%) | ${PERF}"
exit 0
