#!/usr/bin/env bash
#
# system_health.sh - lightweight host health check for Linux servers.
#
# Collects CPU, memory, disk (all mounted filesystems), load average and the
# top 5 processes by memory, appends a timestamped entry to a log file (with
# size-based rotation) and exits with a monitoring-friendly code:
#
#   0 = healthy   1 = warning   2 = critical   3 = script/usage error
#
# Run with --help for all options.

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly VERSION="1.0.0"

# ------------------------------------------------------------------ defaults
CPU_WARN=90
MEM_WARN=85
DISK_WARN=80
CPU_CRIT=95
MEM_CRIT=95
DISK_CRIT=90
LOG_FILE="${HEALTH_LOG_FILE:-./health_log.txt}"
MAX_LOG_BYTES=$((1024 * 1024)) # rotate at 1 MiB
KEEP_LOGS=5                    # keep health_log.txt.1 .. .5
OUTPUT_JSON=false
QUIET=false
WEBHOOK_URL="${HEALTH_WEBHOOK_URL:-}" # Slack / Discord incoming webhook (optional)

readonly EXIT_OK=0 EXIT_WARN=1 EXIT_CRIT=2 EXIT_ERROR=3

usage() {
	cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Check CPU, memory, disk and load on a Linux host and log the result.

Thresholds (percent, integers 1-100):
  --cpu N          CPU usage warning threshold        (default: ${CPU_WARN})
  --mem N          Memory usage warning threshold     (default: ${MEM_WARN})
  --disk N         Disk usage warning threshold       (default: ${DISK_WARN})
  --cpu-crit N     CPU usage critical threshold       (default: ${CPU_CRIT})
  --mem-crit N     Memory usage critical threshold    (default: ${MEM_CRIT})
  --disk-crit N    Disk usage critical threshold      (default: ${DISK_CRIT})

Output and logging:
  --json           Print the report as JSON (also logged as one JSON line)
  --log-file PATH  Log file to append to             (default: ${LOG_FILE})
  --max-size BYTES Rotate the log when it exceeds this size (default: ${MAX_LOG_BYTES})
  --keep N         Number of rotated logs to keep    (default: ${KEEP_LOGS})
  -q, --quiet      Do not print the report, only log it (warnings still go to stderr)
  -h, --help       Show this help and exit
  -V, --version    Show version and exit

Environment:
  HEALTH_LOG_FILE      Default for --log-file
  HEALTH_WEBHOOK_URL   If set, a Slack/Discord-compatible webhook is called
                       when the status is warning or critical

Exit codes:
  0 healthy, 1 warning, 2 critical, 3 usage or runtime error

Examples:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} --disk 70 --cpu 85 --mem 80
  ${SCRIPT_NAME} --json --log-file /var/log/system-health/health_log.txt
EOF
}

die() {
	printf '[ERROR] %s\n' "$*" >&2
	exit "${EXIT_ERROR}"
}

require_percent() {
	local name="$1" value="$2"
	if ! [[ "${value}" =~ ^[0-9]+$ ]] || ((value < 1 || value > 100)); then
		die "${name} must be an integer between 1 and 100 (got '${value}')"
	fi
}

require_positive_int() {
	local name="$1" value="$2"
	if ! [[ "${value}" =~ ^[0-9]+$ ]] || ((value < 1)); then
		die "${name} must be a positive integer (got '${value}')"
	fi
}

parse_args() {
	local opt
	while (($# > 0)); do
		opt="$1"
		case "${opt}" in
		--cpu | --mem | --disk | --cpu-crit | --mem-crit | --disk-crit | --log-file | --max-size | --keep)
			(($# >= 2)) || die "option ${opt} requires a value"
			case "${opt}" in
			--cpu) CPU_WARN="$2" ;;
			--mem) MEM_WARN="$2" ;;
			--disk) DISK_WARN="$2" ;;
			--cpu-crit) CPU_CRIT="$2" ;;
			--mem-crit) MEM_CRIT="$2" ;;
			--disk-crit) DISK_CRIT="$2" ;;
			--log-file) LOG_FILE="$2" ;;
			--max-size) MAX_LOG_BYTES="$2" ;;
			--keep) KEEP_LOGS="$2" ;;
			esac
			shift
			;;
		--json) OUTPUT_JSON=true ;;
		-q | --quiet) QUIET=true ;;
		-h | --help)
			usage
			exit "${EXIT_OK}"
			;;
		-V | --version)
			printf '%s %s\n' "${SCRIPT_NAME}" "${VERSION}"
			exit "${EXIT_OK}"
			;;
		*) die "unknown option: $1 (see --help)" ;;
		esac
		shift
	done

	local pair
	for pair in "--cpu:${CPU_WARN}" "--mem:${MEM_WARN}" "--disk:${DISK_WARN}" \
		"--cpu-crit:${CPU_CRIT}" "--mem-crit:${MEM_CRIT}" "--disk-crit:${DISK_CRIT}"; do
		require_percent "${pair%%:*}" "${pair#*:}"
	done
	require_positive_int "--max-size" "${MAX_LOG_BYTES}"
	require_positive_int "--keep" "${KEEP_LOGS}"
	((CPU_CRIT >= CPU_WARN)) || die "--cpu-crit (${CPU_CRIT}) must be >= --cpu (${CPU_WARN})"
	((MEM_CRIT >= MEM_WARN)) || die "--mem-crit (${MEM_CRIT}) must be >= --mem (${MEM_WARN})"
	((DISK_CRIT >= DISK_WARN)) || die "--disk-crit (${DISK_CRIT}) must be >= --disk (${DISK_WARN})"
}

check_dependencies() {
	[[ "$(uname -s)" == "Linux" ]] || die "this script reads /proc and supports Linux only"
	local cmd
	for cmd in awk df ps sort head date; do
		command -v "${cmd}" >/dev/null 2>&1 || die "required command not found: ${cmd}"
	done
	[[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || die "/proc is not readable"
}

# ------------------------------------------------------------------ collectors

# CPU usage in percent, from two /proc/stat samples one second apart.
cpu_usage() {
	local -a a b
	read -r -a a < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
	sleep 1
	read -r -a b < <(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9, $5+$6}' /proc/stat)
	local total=$((b[0] - a[0])) idle=$((b[1] - a[1]))
	if ((total <= 0)); then
		printf '0.0'
		return
	fi
	awk -v t="${total}" -v i="${idle}" 'BEGIN { printf "%.1f", (t - i) * 100 / t }'
}

# Prints: "<used_percent> <used_mib> <total_mib>" (uses MemAvailable, i.e.
# page cache that can be reclaimed is not counted as used).
memory_usage() {
	awk '
		/^MemTotal:/     { total = $2 }
		/^MemAvailable:/ { avail = $2 }
		END {
			if (total == 0) { print "0.0 0 0"; exit }
			used = total - avail
			printf "%.1f %d %d\n", used * 100 / total, used / 1024, total / 1024
		}' /proc/meminfo
}

# Prints one line per real mounted filesystem:
#   "<mountpoint> <used_percent> <used_kib> <size_kib> <device>"
# Pseudo / virtual filesystems and read-only squashfs/loop images are skipped.
disk_usage() {
	df -P -k 2>/dev/null | awk '
		NR == 1 { next }
		$1 ~ /^(tmpfs|devtmpfs|udev|shm|none|overlay|efivarfs|squashfs)$/ { next }
		$1 ~ /^\/dev\/loop/ { next }
		$6 ~ /^\/(proc|sys|dev|run)(\/|$)/ { next }
		$2 == 0 { next }
		{ pct = $5; sub(/%/, "", pct); print $6, pct, $3, $2, $1 }' || true
}

load_average() {
	local l1 l5 l15 _rest
	read -r l1 l5 l15 _rest </proc/loadavg
	printf '%s %s %s %s\n' "${l1}" "${l5}" "${l15}" "$(nproc 2>/dev/null || echo 1)"
}

# Prints: "<pid>\t<user>\t<%mem>\t<rss_mib>\t<command>" for the top 5.
top_memory_processes() {
	ps -eo pid=,user=,pmem=,rss=,comm= --sort=-rss 2>/dev/null | head -n 5 |
		awk '{
			cmd = $5
			for (i = 6; i <= NF; i++) cmd = cmd " " $i   # command names may contain spaces
			printf "%s\t%s\t%s\t%.1f\t%s\n", $1, $2, $3, $4 / 1024, cmd
		}' || true
}

# ------------------------------------------------------------------ helpers

json_escape() {
	local s="$1"
	s="${s//\\/\\\\}"
	s="${s//\"/\\\"}"
	s="${s//$'\n'/\\n}"
	s="${s//$'\t'/\\t}"
	s="${s//$'\r'/\\r}"
	printf '%s' "${s}"
}

# Compare a float against an integer threshold: returns 0 if value >= limit.
ge() { awk -v v="$1" -v l="$2" 'BEGIN { exit !(v >= l) }'; }

STATUS=${EXIT_OK}
declare -a MESSAGES=()

# Record a finding and raise the overall status if needed.
evaluate() {
	local what="$1" value="$2" warn="$3" crit="$4"
	if ge "${value}" "${crit}"; then
		MESSAGES+=("[CRITICAL] ${what} is ${value}% (critical threshold ${crit}%)")
		STATUS=${EXIT_CRIT}
	elif ge "${value}" "${warn}"; then
		MESSAGES+=("[WARNING] ${what} is ${value}% (threshold ${warn}%)")
		((STATUS >= EXIT_WARN)) || STATUS=${EXIT_WARN}
	fi
}

status_name() {
	case "$1" in
	0) echo "healthy" ;;
	1) echo "warning" ;;
	*) echo "critical" ;;
	esac
}

# Size-based rotation: health_log.txt -> .1 -> .2 ... -> .KEEP (oldest dropped).
rotate_log() {
	[[ -f "${LOG_FILE}" ]] || return 0
	local size
	size=$(wc -c <"${LOG_FILE}")
	((size >= MAX_LOG_BYTES)) || return 0

	local i
	rm -f -- "${LOG_FILE}.${KEEP_LOGS}"
	for ((i = KEEP_LOGS - 1; i >= 1; i--)); do
		[[ -f "${LOG_FILE}.${i}" ]] && mv -f -- "${LOG_FILE}.${i}" "${LOG_FILE}.$((i + 1))"
	done
	mv -f -- "${LOG_FILE}" "${LOG_FILE}.1"
}

send_webhook() {
	local text="$1"
	[[ -n "${WEBHOOK_URL}" ]] || return 0
	command -v curl >/dev/null 2>&1 || {
		printf '[ERROR] curl not found, cannot send webhook\n' >&2
		return 0
	}
	local escaped payload
	escaped=$(json_escape "${text}")
	# "text" is read by Slack, "content" by Discord; each ignores the other.
	payload=$(printf '{"text":"%s","content":"%s"}' "${escaped}" "${escaped}")
	curl -fsS -m 10 -X POST -H 'Content-Type: application/json' \
		--data "${payload}" "${WEBHOOK_URL}" >/dev/null ||
		printf '[ERROR] webhook delivery failed\n' >&2
}

# ------------------------------------------------------------------ main
main() {
	parse_args "$@"
	check_dependencies

	local log_dir
	log_dir=$(dirname -- "${LOG_FILE}")
	mkdir -p -- "${log_dir}" || die "cannot create log directory ${log_dir}"

	# Prevent overlapping runs (e.g. a slow run and the next timer tick).
	if command -v flock >/dev/null 2>&1; then
		exec 9>"${LOG_FILE}.lock" || die "cannot open lock file ${LOG_FILE}.lock"
		flock -n 9 || die "another instance is already running"
	fi

	local timestamp hostname_
	timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	hostname_=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)

	local cpu mem_pct mem_used mem_total l1 l5 l15 cores
	cpu=$(cpu_usage)
	read -r mem_pct mem_used mem_total < <(memory_usage)
	read -r l1 l5 l15 cores < <(load_average)

	local -a disks procs
	mapfile -t disks < <(disk_usage)
	mapfile -t procs < <(top_memory_processes)

	evaluate "CPU usage" "${cpu}" "${CPU_WARN}" "${CPU_CRIT}"
	evaluate "Memory usage" "${mem_pct}" "${MEM_WARN}" "${MEM_CRIT}"
	local line mount pct used size dev
	for line in "${disks[@]}"; do
		IFS=' ' read -r mount pct used size dev <<<"${line}"
		evaluate "Disk usage on ${mount}" "${pct}" "${DISK_WARN}" "${DISK_CRIT}"
	done

	local status_txt
	status_txt=$(status_name "${STATUS}")

	local report
	if [[ "${OUTPUT_JSON}" == true ]]; then
		local disks_json="" procs_json="" msgs_json="" sep
		sep=""
		for line in "${disks[@]}"; do
			IFS=' ' read -r mount pct used size dev <<<"${line}"
			disks_json+="${sep}{\"mount\":\"$(json_escape "${mount}")\",\"device\":\"$(json_escape "${dev}")\",\"used_percent\":${pct},\"used_kib\":${used},\"size_kib\":${size}}"
			sep=","
		done
		sep=""
		local pid user pmem rss cmd
		for line in "${procs[@]}"; do
			IFS=$'\t' read -r pid user pmem rss cmd <<<"${line}"
			procs_json+="${sep}{\"pid\":${pid},\"user\":\"$(json_escape "${user}")\",\"mem_percent\":${pmem},\"rss_mib\":${rss},\"command\":\"$(json_escape "${cmd}")\"}"
			sep=","
		done
		sep=""
		for line in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do
			msgs_json+="${sep}\"$(json_escape "${line}")\""
			sep=","
		done
		report=$(printf '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%d,"cpu_percent":%s,"memory":{"used_percent":%s,"used_mib":%s,"total_mib":%s},"load_average":{"1m":%s,"5m":%s,"15m":%s,"cores":%s},"disks":[%s],"top_memory_processes":[%s],"thresholds":{"cpu":%d,"mem":%d,"disk":%d,"cpu_crit":%d,"mem_crit":%d,"disk_crit":%d},"messages":[%s]}' \
			"${timestamp}" "$(json_escape "${hostname_}")" "${status_txt}" "${STATUS}" \
			"${cpu}" "${mem_pct}" "${mem_used}" "${mem_total}" "${l1}" "${l5}" "${l15}" "${cores}" \
			"${disks_json}" "${procs_json}" \
			"${CPU_WARN}" "${MEM_WARN}" "${DISK_WARN}" "${CPU_CRIT}" "${MEM_CRIT}" "${DISK_CRIT}" \
			"${msgs_json}")
	else
		local pid user pmem rss cmd
		report=$(
			printf '===== %s | host=%s | status=%s =====\n' "${timestamp}" "${hostname_}" "${status_txt^^}"
			printf 'CPU usage    : %s%%\n' "${cpu}"
			printf 'Memory usage : %s%% (%s MiB / %s MiB)\n' "${mem_pct}" "${mem_used}" "${mem_total}"
			printf 'Load average : %s %s %s (%s cores)\n' "${l1}" "${l5}" "${l15}" "${cores}"
			printf 'Disk usage   :\n'
			for line in "${disks[@]}"; do
				IFS=' ' read -r mount pct used size dev <<<"${line}"
				printf '  %-25s %3s%%  (%s)\n' "${mount}" "${pct}" "${dev}"
			done
			printf 'Top 5 processes by memory:\n'
			printf '  %-8s %-12s %6s %10s  %s\n' PID USER %MEM RSS_MiB COMMAND
			for line in "${procs[@]}"; do
				IFS=$'\t' read -r pid user pmem rss cmd <<<"${line}"
				printf '  %-8s %-12s %6s %10s  %s\n' "${pid}" "${user}" "${pmem}" "${rss}" "${cmd}"
			done
			for line in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do
				printf '%s\n' "${line}"
			done
		)
	fi

	rotate_log
	printf '%s\n' "${report}" >>"${LOG_FILE}" || die "cannot write to ${LOG_FILE}"

	if [[ "${QUIET}" == false ]]; then
		printf '%s\n' "${report}"
	fi
	# Warnings always reach stderr so cron/systemd capture them even with --quiet/--json.
	for line in "${MESSAGES[@]+"${MESSAGES[@]}"}"; do
		printf '%s\n' "${line}" >&2
	done

	if ((STATUS != EXIT_OK)); then
		local IFS=$'\n'
		send_webhook "$(printf ':warning: %s on %s is %s\n%s' "${SCRIPT_NAME}" "${hostname_}" "${status_txt^^}" "${MESSAGES[*]}")"
	fi

	return "${STATUS}"
}

main "$@"
