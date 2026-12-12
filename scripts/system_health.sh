#!/usr/bin/env bash
#
# system_health.sh - lightweight host health check for production servers.
#
# Exit codes: 0 = healthy, 1 = warning, 2 = critical, 3 = usage/runtime error
#
set -euo pipefail

CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
CRIT_DELTA=10                 # critical = warning threshold + CRIT_DELTA
LOG_FILE="${HEALTH_LOG:-./health_log.txt}"
MAX_BYTES=1048576             # rotate at 1 MiB
KEEP=5                        # rotated files to keep
JSON=0
STATUS=0
WARNINGS=()

usage() {
  cat <<USAGE
Usage: ${0##*/} [options]

Collects CPU, memory, disk (all mounts), load average and the top 5 memory
consuming processes, appends a timestamped entry to the log file and prints it.

Options:
  --cpu N          CPU warning threshold in percent        (default ${CPU_WARN})
  --mem N          Memory warning threshold in percent     (default ${MEM_WARN})
  --disk N         Disk warning threshold in percent       (default ${DISK_WARN})
  --crit-delta N   Critical = warning + N percentage points (default ${CRIT_DELTA})
  --json           Emit one JSON object per run (stdout and log file)
  --log-file PATH  Log file path                            (default ${LOG_FILE})
  --max-size BYTES Rotate log when larger than BYTES        (default ${MAX_BYTES})
  --keep N         Number of rotated logs to keep           (default ${KEEP})
  -h, --help       Show this help

Environment:
  HEALTH_LOG           default log file path
  HEALTH_WEBHOOK_URL   optional Slack/Discord-compatible webhook; notified on warning/critical

Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage error
USAGE
}

die() { echo "error: $*" >&2; exit 3; }

need_num() {
  [[ $# -ge 2 && $2 =~ ^[0-9]+$ ]] || die "$1 requires a non-negative integer"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu)        need_num "$@"; CPU_WARN=$2; shift 2 ;;
    --mem)        need_num "$@"; MEM_WARN=$2; shift 2 ;;
    --disk)       need_num "$@"; DISK_WARN=$2; shift 2 ;;
    --crit-delta) need_num "$@"; CRIT_DELTA=$2; shift 2 ;;
    --max-size)   need_num "$@"; MAX_BYTES=$2; shift 2 ;;
    --keep)       need_num "$@"; KEEP=$2; shift 2 ;;
    --log-file)   [[ $# -ge 2 ]] || die "--log-file requires a path"; LOG_FILE=$2; shift 2 ;;
    --json)       JSON=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            usage >&2; die "unknown option: $1" ;;
  esac
done

# float "a >= b"
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

# check <label> <value> <warn_threshold>
check() {
  local label=$1 value=$2 warn=$3 crit
  crit=$((warn + CRIT_DELTA))
  if ge "$value" "$crit"; then
    WARNINGS+=("[CRITICAL] ${label} at ${value}% (critical >= ${crit}%)")
    STATUS=2
  elif ge "$value" "$warn"; then
    WARNINGS+=("[WARNING] ${label} at ${value}% (warning >= ${warn}%)")
    [[ $STATUS -lt 1 ]] && STATUS=1
  fi
  return 0
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

cpu_usage() {
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  local idle=$(( (i2 + w2) - (i1 + w1) ))
  local total=$(( (u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2) - (u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1) ))
  awk -v t="$total" -v i="$idle" 'BEGIN { if (t <= 0) print "0.0"; else printf "%.1f", (t - i) * 100 / t }'
}

mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END { if (t > 0) printf "%.1f", (t - a) * 100 / t; else print "0.0" }' /proc/meminfo
}

rotate_log() {
  [[ -f $LOG_FILE ]] || return 0
  local size
  size=$(wc -c < "$LOG_FILE")
  [[ $size -lt $MAX_BYTES ]] && return 0
  local i
  for ((i = KEEP - 1; i >= 1; i--)); do
    [[ -f "${LOG_FILE}.${i}" ]] && mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
  done
  mv -f "$LOG_FILE" "${LOG_FILE}.1"
  : > "$LOG_FILE"
}

# ---------------------------------------------------------------- collect
TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HOST=$(hostname)
CPU=$(cpu_usage)
MEM=$(mem_usage)
read -r L1 L5 L15 _ < /proc/loadavg
CORES=$(nproc)

DISKS=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR > 1 { gsub("%", "", $5); print $6, $5 }')
TOP=$(ps -eo pid=,comm=,%mem= --sort=-%mem | head -n 5)

check "CPU usage" "$CPU" "$CPU_WARN"
check "Memory usage" "$MEM" "$MEM_WARN"
while read -r mount pct; do
  [[ -n ${mount:-} ]] || continue
  check "Disk ${mount}" "$pct" "$DISK_WARN"
done <<< "$DISKS"

# ---------------------------------------------------------------- format
LABEL=healthy
[[ $STATUS -eq 1 ]] && LABEL=warning
[[ $STATUS -eq 2 ]] && LABEL=critical

if [[ $JSON -eq 1 ]]; then
  disks_json=""
  while read -r mount pct; do
    [[ -n ${mount:-} ]] || continue
    disks_json+="${disks_json:+,}{\"mount\":\"$(json_escape "$mount")\",\"used_percent\":${pct}}"
  done <<< "$DISKS"
  top_json=""
  while read -r pid comm pmem; do
    [[ -n ${pid:-} ]] || continue
    top_json+="${top_json:+,}{\"pid\":${pid},\"command\":\"$(json_escape "$comm")\",\"mem_percent\":${pmem}}"
  done <<< "$TOP"
  warn_json=""
  for w in "${WARNINGS[@]+"${WARNINGS[@]}"}"; do
    warn_json+="${warn_json:+,}\"$(json_escape "$w")\""
  done
  OUTPUT="{\"timestamp\":\"${TS}\",\"host\":\"$(json_escape "$HOST")\",\"status\":\"${LABEL}\",\"exit_code\":${STATUS},\"cpu_percent\":${CPU},\"memory_percent\":${MEM},\"load_average\":{\"1m\":${L1},\"5m\":${L5},\"15m\":${L15},\"cores\":${CORES}},\"disks\":[${disks_json}],\"top_memory_processes\":[${top_json}],\"warnings\":[${warn_json}]}"
else
  OUTPUT="[${TS}] host=${HOST} status=${LABEL}
  cpu=${CPU}% mem=${MEM}% load=${L1} ${L5} ${L15} (cores=${CORES})
  disks:
$(while read -r mount pct; do [[ -n ${mount:-} ]] && echo "    ${mount} ${pct}%"; done <<< "$DISKS")
  top 5 processes by memory (pid command %mem):
$(while read -r pid comm pmem; do [[ -n ${pid:-} ]] && echo "    ${pid} ${comm} ${pmem}%"; done <<< "$TOP")"
fi

# ---------------------------------------------------------------- output
mkdir -p "$(dirname "$LOG_FILE")"
rotate_log
printf '%s\n' "$OUTPUT" >> "$LOG_FILE"
printf '%s\n' "$OUTPUT"

for w in "${WARNINGS[@]+"${WARNINGS[@]}"}"; do
  echo "$w" >&2
done

# Optional bonus: notify a Slack/Discord-compatible webhook (URL comes from the environment only).
if [[ $STATUS -gt 0 && -n ${HEALTH_WEBHOOK_URL:-} ]] && command -v curl >/dev/null 2>&1; then
  msg="${HOST}: ${LABEL}: $(printf '%s; ' "${WARNINGS[@]}")"
  payload="{\"text\":\"$(json_escape "$msg")\",\"content\":\"$(json_escape "$msg")\"}"
  curl -fsS -m 10 -H 'Content-Type: application/json' -d "$payload" "$HEALTH_WEBHOOK_URL" >/dev/null || \
    echo "warning: webhook notification failed" >&2
fi

exit "$STATUS"
