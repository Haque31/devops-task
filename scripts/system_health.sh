#!/usr/bin/env bash
#
# system_health.sh - collect host health metrics, warn on thresholds.
#
# Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage error.
set -euo pipefail

CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
LOAD_WARN=""
CRIT_MARGIN=10
LOG_FILE="${HEALTH_LOG:-./health_log.txt}"
MAX_KB=1024
KEEP=5
JSON=0

usage() {
  cat << USAGE
Usage: $(basename "$0") [options]

Collects CPU, memory, disk and load figures plus the top 5 processes by
memory, appends a timestamped entry to a log file and warns when a
threshold is exceeded.

Options:
  --cpu N            CPU usage warning threshold, percent   (default ${CPU_WARN})
  --mem N            Memory usage warning threshold, percent (default ${MEM_WARN})
  --disk N           Disk usage warning threshold, percent per filesystem (default ${DISK_WARN})
  --load N           1-minute load average warning threshold (default: number of CPU cores)
  --crit-margin N    Critical = threshold + N percentage points (default ${CRIT_MARGIN});
                     for load, critical = 2 x threshold
  --log-file PATH    Log file (default ${LOG_FILE}, or \$HEALTH_LOG)
  --max-size-kb N    Rotate the log when it reaches N KiB (default ${MAX_KB})
  --keep N           Rotated files to keep (default ${KEEP})
  --json             Print and log JSON instead of text
  -h, --help         Show this help

Environment:
  HEALTH_WEBHOOK_URL  If set, a warning/critical result is POSTed to this
                      Slack/Discord-style webhook.

Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage error.
USAGE
}

die() {
  echo "error: $*" >&2
  exit 3
}

is_int() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

need_value() {
  if [ "$#" -lt 2 ]; then
    die "$1 needs a value"
  fi
  if ! is_int "$2"; then
    die "$1 needs a whole number, got '$2'"
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cpu) need_value "$@"; CPU_WARN="$2"; shift 2 ;;
    --mem) need_value "$@"; MEM_WARN="$2"; shift 2 ;;
    --disk) need_value "$@"; DISK_WARN="$2"; shift 2 ;;
    --load) need_value "$@"; LOAD_WARN="$2"; shift 2 ;;
    --crit-margin) need_value "$@"; CRIT_MARGIN="$2"; shift 2 ;;
    --max-size-kb) need_value "$@"; MAX_KB="$2"; shift 2 ;;
    --keep) need_value "$@"; KEEP="$2"; shift 2 ;;
    --log-file)
      if [ "$#" -lt 2 ]; then die "--log-file needs a value"; fi
      LOG_FILE="$2"; shift 2 ;;
    --json) JSON=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

CORES="$(nproc)"
if [ -z "$LOAD_WARN" ]; then
  LOAD_WARN="$CORES"
fi

# ---- collection ------------------------------------------------------------

cpu_usage() {
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  local total1=$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1))
  local total2=$((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2))
  local dt=$((total2 - total1))
  local di=$(((i2 + w2) - (i1 + w1)))
  if [ "$dt" -le 0 ]; then
    echo 0
  else
    echo $((100 * (dt - di) / dt))
  fi
}

mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2}
       END {if (t > 0) printf "%d", (t - a) * 100 / t; else print 0}' /proc/meminfo
}

CPU="$(cpu_usage)"
MEM="$(mem_usage)"
read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg

DISK_MOUNTS=()
DISK_PCTS=()
while read -r mount pct; do
  pct="${pct%\%}"
  if is_int "$pct"; then
    DISK_MOUNTS+=("$mount")
    DISK_PCTS+=("$pct")
  fi
done < <(df -P -x tmpfs -x devtmpfs -x squashfs | awk 'NR > 1 {print $6, $5}')

TOP_PROCS=()
while IFS= read -r line; do
  TOP_PROCS+=("$line")
done < <(ps -eo pid=,comm=,%mem=,%cpu= --sort=-%mem | head -n 5)

# ---- evaluation ------------------------------------------------------------

STATUS=0
ALERTS=()

raise() {
  local level="$1" message="$2"
  ALERTS+=("[${level}] ${message}")
  if [ "$level" = "CRITICAL" ]; then
    STATUS=2
  elif [ "$STATUS" -lt 1 ]; then
    STATUS=1
  fi
}

check_percent() {
  local label="$1" value="$2" warn="$3"
  local crit=$((warn + CRIT_MARGIN))
  if [ "$value" -ge "$crit" ]; then
    raise CRITICAL "${label} at ${value}% (critical at ${crit}%)"
  elif [ "$value" -gt "$warn" ]; then
    raise WARNING "${label} at ${value}% (threshold ${warn}%)"
  fi
}

check_percent "CPU" "$CPU" "$CPU_WARN"
check_percent "Memory" "$MEM" "$MEM_WARN"
for i in "${!DISK_MOUNTS[@]}"; do
  check_percent "Disk ${DISK_MOUNTS[$i]}" "${DISK_PCTS[$i]}" "$DISK_WARN"
done

if awk -v l="$LOAD1" -v w="$LOAD_WARN" 'BEGIN {exit !(l >= 2 * w)}'; then
  raise CRITICAL "Load average ${LOAD1} (critical at 2 x ${LOAD_WARN})"
elif awk -v l="$LOAD1" -v w="$LOAD_WARN" 'BEGIN {exit !(l > w)}'; then
  raise WARNING "Load average ${LOAD1} (threshold ${LOAD_WARN})"
fi

STATUS_NAME="ok"
if [ "$STATUS" -eq 1 ]; then STATUS_NAME="warning"; fi
if [ "$STATUS" -eq 2 ]; then STATUS_NAME="critical"; fi

# ---- output ----------------------------------------------------------------

TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOST="$(hostname)"

json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

build_text() {
  local i line pid comm mem cpu
  echo "=== ${TIMESTAMP} ${HOST} status=${STATUS_NAME} ==="
  echo "CPU usage:     ${CPU}%"
  echo "Memory usage:  ${MEM}%"
  echo "Load average:  ${LOAD1} ${LOAD5} ${LOAD15} (${CORES} cores)"
  echo "Disk usage:"
  for i in "${!DISK_MOUNTS[@]}"; do
    echo "  ${DISK_MOUNTS[$i]}: ${DISK_PCTS[$i]}%"
  done
  echo "Top 5 processes by memory (pid command %mem %cpu):"
  for line in "${TOP_PROCS[@]}"; do
    read -r pid comm mem cpu <<< "$line"
    echo "  ${pid} ${comm} ${mem} ${cpu}"
  done
  for line in ${ALERTS[@]+"${ALERTS[@]}"}; do
    echo "$line"
  done
}

build_json() {
  local i line pid comm mem cpu sep disks="" procs="" alerts=""
  sep=""
  for i in "${!DISK_MOUNTS[@]}"; do
    disks+="${sep}{\"mount\":\"$(json_escape "${DISK_MOUNTS[$i]}")\",\"percent\":${DISK_PCTS[$i]}}"
    sep=","
  done
  sep=""
  for line in "${TOP_PROCS[@]}"; do
    read -r pid comm mem cpu <<< "$line"
    procs+="${sep}{\"pid\":${pid},\"command\":\"$(json_escape "$comm")\",\"mem_percent\":${mem},\"cpu_percent\":${cpu}}"
    sep=","
  done
  sep=""
  for line in ${ALERTS[@]+"${ALERTS[@]}"}; do
    alerts+="${sep}\"$(json_escape "$line")\""
    sep=","
  done
  printf '{"timestamp":"%s","host":"%s","status":"%s","cpu_percent":%d,"memory_percent":%d,' \
    "$TIMESTAMP" "$(json_escape "$HOST")" "$STATUS_NAME" "$CPU" "$MEM"
  printf '"load":{"1m":%s,"5m":%s,"15m":%s,"cores":%d},' "$LOAD1" "$LOAD5" "$LOAD15" "$CORES"
  printf '"disks":[%s],"top_processes":[%s],"alerts":[%s]}\n' "$disks" "$procs" "$alerts"
}

rotate_log() {
  if [ ! -f "$LOG_FILE" ]; then
    return 0
  fi
  local size_kb i
  size_kb=$(($(stat -c %s "$LOG_FILE") / 1024))
  if [ "$size_kb" -lt "$MAX_KB" ]; then
    return 0
  fi
  for ((i = KEEP - 1; i >= 1; i--)); do
    if [ -f "${LOG_FILE}.${i}" ]; then
      mv -f "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
    fi
  done
  mv -f "$LOG_FILE" "${LOG_FILE}.1"
}

if [ "$JSON" -eq 1 ]; then
  OUTPUT="$(build_json)"
else
  OUTPUT="$(build_text)"
fi

rotate_log
echo "$OUTPUT" >> "$LOG_FILE"
echo "$OUTPUT"

if [ "$JSON" -eq 1 ]; then
  for line in ${ALERTS[@]+"${ALERTS[@]}"}; do
    echo "$line" >&2
  done
fi

if [ "$STATUS" -gt 0 ] && [ -n "${HEALTH_WEBHOOK_URL:-}" ]; then
  summary="${HOST}: ${STATUS_NAME} - ${ALERTS[*]}"
  payload="{\"text\":\"$(json_escape "$summary")\",\"content\":\"$(json_escape "$summary")\"}"
  curl -fsS --max-time 5 -H 'Content-Type: application/json' \
    -d "$payload" "$HEALTH_WEBHOOK_URL" > /dev/null || echo "webhook delivery failed" >&2
fi

exit "$STATUS"
