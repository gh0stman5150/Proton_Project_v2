#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTANCE_COMMON_SCRIPT="${PROTON_INSTANCE_COMMON_SCRIPT:-${SCRIPT_DIR}/proton-instance-common.sh}"
if [[ ! -f "$INSTANCE_COMMON_SCRIPT" ]]; then
	echo "ERROR: Proton instance helper not found: $INSTANCE_COMMON_SCRIPT" >&2
	exit 1
fi
# shellcheck disable=SC1090
source "$INSTANCE_COMMON_SCRIPT"
PROTON_PORT_FORWARD_ENV="${PROTON_PORT_FORWARD_ENV:-/etc/proton/proton-port-forward.env}"
proton_instance_init "${1:-}" "$PROTON_PORT_FORWARD_ENV"

if [[ $# -gt 2 ]]; then
	echo "ERROR: Usage: ${0##*/} INSTANCE [loop|once]" >&2
	exit 1
fi

MODE="${2:-loop}"
WG_PROFILE="${WG_PROFILE:-proton}"
VPN_INTERFACE="${VPN_INTERFACE:-$WG_PROFILE}"
NATPMP_GATEWAY="${NATPMP_GATEWAY:-10.2.0.1}"
LOG_TAG="${LOG_TAG:-proton-port}"
CHECK_INTERVAL="${CHECK_INTERVAL:-45}"
MAX_FAILURES="${MAX_FAILURES:-5}"
# When a server that has already proven it can forward ports hits MAX_FAILURES,
# the failure is treated as a transient NAT-PMP hiccup and the tunnel is kept in
# place (so the forwarded port -- and the qBittorrent container -- stay stable).
# After this many consecutive transient windows without a successful port, fall
# back to a full reconnect so a genuinely dead proven server still recovers.
PROVEN_TRANSIENT_MAX_KEEPS="${PROVEN_TRANSIENT_MAX_KEEPS:-5}"
PORT_LEASE_SECONDS="${PORT_LEASE_SECONDS:-60}"
NATPMP_TIMEOUT_SECONDS="${NATPMP_TIMEOUT_SECONDS:-15}"
NATPMP_LOCK_WAIT_SECONDS="${NATPMP_LOCK_WAIT_SECONDS:-5}"
QBT_SYNC_TIMEOUT_SECONDS="${QBT_SYNC_TIMEOUT_SECONDS:-120}"
# Renewals that keep the same port only re-run the qBittorrent sync (which also
# repairs listen-port, published-port, and route drift) at this cadence.
QBT_SYNC_DRIFT_INTERVAL_SECONDS="${QBT_SYNC_DRIFT_INTERVAL_SECONDS:-300}"
# A failed sync of the same port is retried after this delay, doubling per
# consecutive failure up to the maximum. A new port still syncs immediately.
QBT_SYNC_RETRY_BACKOFF_SECONDS="${QBT_SYNC_RETRY_BACKOFF_SECONDS:-30}"
QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS="${QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS:-300}"
NATPMP_KILL_AFTER_SECONDS=2
LEASE_RENEW_MARGIN_SECONDS=5
for setting in CHECK_INTERVAL PORT_LEASE_SECONDS NATPMP_TIMEOUT_SECONDS NATPMP_LOCK_WAIT_SECONDS QBT_SYNC_TIMEOUT_SECONDS QBT_SYNC_DRIFT_INTERVAL_SECONDS QBT_SYNC_RETRY_BACKOFF_SECONDS QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS; do
	if [[ ! "${!setting}" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
		echo "ERROR: $setting must be a non-negative integer." >&2
		exit 1
	fi
done
RENEW_BUDGET_SECONDS=$((2 * NATPMP_LOCK_WAIT_SECONDS + 2 * (NATPMP_TIMEOUT_SECONDS + NATPMP_KILL_AFTER_SECONDS) + LEASE_RENEW_MARGIN_SECONDS))
if ((NATPMP_TIMEOUT_SECONDS < 1 || QBT_SYNC_TIMEOUT_SECONDS < 1 || PORT_LEASE_SECONDS <= RENEW_BUDGET_SECONDS)); then
	echo "ERROR: PORT_LEASE_SECONDS must exceed the NAT-PMP renewal budget ($RENEW_BUDGET_SECONDS seconds)." >&2
	exit 1
fi
RENEW_INTERVAL_SECONDS=$((PORT_LEASE_SECONDS - RENEW_BUDGET_SECONDS))
if ((CHECK_INTERVAL < RENEW_INTERVAL_SECONDS)); then RENEW_INTERVAL_SECONDS="$CHECK_INTERVAL"; fi
WG_UP_SCRIPT="${WG_UP_SCRIPT:-/usr/local/bin/proton/proton-wg-up-safe.sh}"
QBITTORRENT_SYNC_SCRIPT="${QBITTORRENT_SYNC_SCRIPT:-/usr/local/bin/proton/proton-qbittorrent-sync-safe.sh}"
SERVER_POOL_ENABLED="${SERVER_POOL_ENABLED:-auto}"
SERVER_MANAGER_SCRIPT="${SERVER_MANAGER_SCRIPT:-/usr/local/bin/proton/proton-server-manager.sh}"
WG_POOL_DIR="${WG_POOL_DIR:-/etc/wireguard/proton-pool}"
PF_CAPABLE_PROFILES_FILE="${PF_CAPABLE_PROFILES_FILE:-/etc/proton/pf-capable-profiles.tsv}"
# Docker IPv4 fallback ownership, with the defaults proton-wg-up-safe.sh uses.
DOCKER_FALLBACK_VPN_ROUTING="${DOCKER_FALLBACK_VPN_ROUTING:-on}"
DOCKER_FALLBACK_INSTANCE="${DOCKER_FALLBACK_INSTANCE:-sonarr}"
# Exit-IP DNSBL screen (loop mode only; see the server pool runbook). auto
# screens and rotates only the Docker IPv4 fallback owner, log screens and
# reports without rotating, off disables lookups. These defaults apply when
# /etc/proton/proton-port-forward.env predates them.
EXIT_DNSBL_CHECK="${EXIT_DNSBL_CHECK:-auto}"
EXIT_DNSBL_ZONE="${EXIT_DNSBL_ZONE:-dnsbl.dronebl.org}"
EXIT_DNSBL_COOLDOWN_SECONDS="${EXIT_DNSBL_COOLDOWN_SECONDS:-86400}"
EXIT_DNSBL_RECHECK_SECONDS="${EXIT_DNSBL_RECHECK_SECONDS:-3600}"
EXIT_DNSBL_RETRY_SECONDS="${EXIT_DNSBL_RETRY_SECONDS:-300}"
EXIT_DNSBL_MAX_ROTATIONS="${EXIT_DNSBL_MAX_ROTATIONS:-3}"
EXIT_DNSBL_ROTATION_WINDOW_SECONDS="${EXIT_DNSBL_ROTATION_WINDOW_SECONDS:-86400}"
EXIT_DNSBL_LEDGER_FILE="${STATE_DIR}/exit-dnsbl-rotations.tsv"
EXIT_DNSBL_REASON=dnsbl-listed
# A rotation's mark-bad waits on the global selector lock for at most 5 seconds
# plus a 2-second kill allowance, and starts only while the live lease leaves
# at least 8 seconds before the next renewal must begin. The renewal itself and
# the lookups get 2 more seconds, so lease timings that leave less than 10
# seconds beyond the renewal budget make the screen report only.
EXIT_DNSBL_MARK_SECONDS=5
EXIT_DNSBL_MIN_LEASE_SLACK_SECONDS=8
EXIT_DNSBL_RENEW_HEADROOM_SECONDS=2
EXIT_DNSBL_SYNC_HOLD_RENEWALS=2
CURRENT_WG_PROFILE="$WG_PROFILE"

log() {
	echo "$(date '+%F %T') | $*" | systemd-cat -t "$LOG_TAG"
}

require_command() {
	local cmd="$1"

	if ! command -v "$cmd" >/dev/null 2>&1; then
		log "ERROR: Required command '$cmd' is not installed."
		exit 1
	fi
}

for cmd in awk cat chmod date flock grep ip mkdir mktemp mv natpmpc rm sleep systemd-cat timeout; do
	require_command "$cmd"
done

ensure_directory() {
	local dir="$1"
	local mode="${2:-}"
	local created=0

	if [[ ! -d "$dir" ]]; then
		mkdir -p "$dir"
		created=1
	fi

	if ((created)) && [[ -n "$mode" ]]; then
		chmod "$mode" "$dir"
	fi
}

ensure_directory "$STATE_DIR" 700

case "$MODE" in
loop | once) ;;
*)
	log "ERROR: Unsupported mode '$MODE' (expected 'loop' or 'once')"
	exit 1
	;;
esac

server_pool_requested() {
	case "$SERVER_POOL_ENABLED" in
	1 | true | yes | on)
		return 0
		;;
	auto)
		compgen -G "$WG_POOL_DIR/*.conf" >/dev/null
		;;
	*)
		return 1
		;;
	esac
}

load_selected_server() {
	if ! server_pool_requested; then
		CURRENT_WG_PROFILE="$WG_PROFILE"
		return 0
	fi

	if [[ -f "$SERVER_SELECTION_FILE" ]]; then
		# shellcheck disable=SC1090
		source "$SERVER_SELECTION_FILE"
		# CURRENT_WG_PROFILE tracks the selected SERVER for pool health
		# reporting (mark-bad/mark-capable). VPN_INTERFACE stays the
		# per-instance interface name from proton.env so get_ip and the
		# per-instance NAT-PMP gateway route resolve to this instance's tunnel
		# even when two instances pick the same Proton server.
		CURRENT_WG_PROFILE="${SELECTED_WG_PROFILE:-$WG_PROFILE}"
	else
		CURRENT_WG_PROFILE="$WG_PROFILE"
	fi
}

profile_in_state_file() {
	local file="$1"
	local profile="$2"

	[[ -f "$file" ]] || return 1

	awk -F '\t' -v profile="$profile" '
        $1 == profile { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$file"
}

profile_is_known_capable() {
	local profile="$1"

	[[ -n "$profile" ]] || return 1
	profile_in_state_file "$PF_CAPABLE_PROFILES_FILE" "$profile"
}

get_ip() {
	ip -4 addr show "$VPN_INTERFACE" 2>/dev/null |
		awk '/inet / { sub(/\/.*/, "", $2); print $2 }' || true
}

request_port() {
	refresh_port 0
}

refresh_port() (
	local port="$1"
	local udp_output tcp_output udp_port tcp_port generation started udp_lifetime tcp_lifetime lifetime
	exec 203>"${STATE_DIR}/lifecycle.lock" || return 1
	flock -w "$NATPMP_LOCK_WAIT_SECONDS" 203 || return 1
	exec 202>"${STATE_DIR}/natpmp.lock" || return 1
	flock -w "$NATPMP_LOCK_WAIT_SECONDS" 202 || return 1
	generation="$(cat "${STATE_DIR}/tunnel-generation")" || return 1
	started="$(date +%s)" || return 1
	udp_output="$(timeout --kill-after="${NATPMP_KILL_AFTER_SECONDS}s" "${NATPMP_TIMEOUT_SECONDS}s" natpmpc -a 1 "$port" udp "$PORT_LEASE_SECONDS" -g "$NATPMP_GATEWAY")" || return 1
	parse_natpmp_mapping "$udp_output"
	udp_port="$NATPMP_MAPPED_PORT"
	[[ "$udp_port" =~ ^[1-9][0-9]{0,4}$ ]] && ((udp_port <= 65535)) || return 1
	udp_lifetime="$NATPMP_MAPPED_LIFETIME"
	valid_lifetime "$udp_lifetime" || return 1
	tcp_output="$(timeout --kill-after="${NATPMP_KILL_AFTER_SECONDS}s" "${NATPMP_TIMEOUT_SECONDS}s" natpmpc -a 1 "$udp_port" tcp "$PORT_LEASE_SECONDS" -g "$NATPMP_GATEWAY")" || return 1
	parse_natpmp_mapping "$tcp_output"
	tcp_port="$NATPMP_MAPPED_PORT"
	[[ "$tcp_port" == "$udp_port" && "$generation" == "$(cat "${STATE_DIR}/tunnel-generation")" ]] || return 1
	tcp_lifetime="$NATPMP_MAPPED_LIFETIME"
	valid_lifetime "$tcp_lifetime" || return 1
	lifetime="$PORT_LEASE_SECONDS"
	if ((udp_lifetime < lifetime)); then lifetime="$udp_lifetime"; fi
	if ((tcp_lifetime < lifetime)); then lifetime="$tcp_lifetime"; fi
	save_state "$tcp_port" "$(get_ip)" "$generation" "$started" "$lifetime" || return 1
	printf '%s\n' "$tcp_output"
)

# Sets NATPMP_MAPPED_PORT (fourth field) and NATPMP_MAPPED_LIFETIME (the
# field after "lifetime") from the first "Mapped public port" line of natpmpc
# output, and NATPMP_PUBLIC_IP from the first line that starts exactly with
# "Public IP address : " (printed before the mapping), without forking. Each
# is empty when its line is absent.
parse_natpmp_mapping() {
	local line field
	local -a fields
	NATPMP_MAPPED_PORT=""
	NATPMP_MAPPED_LIFETIME=""
	NATPMP_PUBLIC_IP=""
	while IFS= read -r line; do
		if [[ -z "$NATPMP_PUBLIC_IP" && "$line" == "Public IP address : "* ]]; then
			NATPMP_PUBLIC_IP="${line#"Public IP address : "}"
			continue
		fi
		[[ "$line" == *"Mapped public port"* ]] || continue
		read -r -a fields <<<"$line"
		NATPMP_MAPPED_PORT="${fields[3]:-}"
		for ((field = 0; field < ${#fields[@]} - 1; field++)); do
			if [[ "${fields[field]}" == lifetime ]]; then
				NATPMP_MAPPED_LIFETIME="${fields[field + 1]}"
				break
			fi
		done
		return 0
	done <<<"$1"
}

valid_lifetime() {
	[[ "$1" =~ ^[1-9][0-9]{0,9}$ ]]
}

save_state() {
	local new_port="$1"
	local new_ip="$2"
	local generation="$3" started="$4" lifetime="$5"
	local current_port="" current_ip="" changed="" temporary now key value seen="|"

	now="$(date +%s)" || return 1
	((started + lifetime > now + LEASE_RENEW_MARGIN_SECONDS)) || return 1
	[[ -n "$new_ip" && "$new_ip" == "${WG_TUNNEL_ADDRESS%%/*}" ]] || return 1
	[[ -n "$PROTON_BOOT_ID" ]] || return 1

	# One builtin pass; the first occurrence of each key wins.
	if [[ -r "$STATE_FILE" ]]; then
		while IFS='=' read -r key value || [[ -n "$key" ]]; do
			[[ "$seen" != *"|$key|"* ]] || continue
			seen+="$key|"
			case "$key" in
			CURRENT_PORT) current_port="$value" ;;
			CURRENT_IP) current_ip="$value" ;;
			PORT_CHANGED_AT) changed="$value" ;;
			esac
		done <"$STATE_FILE"
	fi
	if [[ "$current_port" != "$new_port" || "$current_ip" != "$new_ip" || -z "$changed" ]]; then changed="$started"; fi

	umask 077
	temporary="$(mktemp "${STATE_FILE}.XXXXXX")" || return 1
	{
		echo "CURRENT_PORT=$new_port"
		echo "CURRENT_IP=$new_ip"
		echo "LEASE_EXPIRES_AT=$((started + lifetime))"
		echo "LEASE_BOOT_ID=$PROTON_BOOT_ID"
		echo "LEASE_GENERATION=$generation"
		echo "PORT_CHANGED_AT=$changed"
	} >"$temporary" || {
		rm -f "$temporary"
		return 1
	}
	mv -f "$temporary" "$STATE_FILE" || {
		rm -f "$temporary"
		return 1
	}
}

load_state_ip() {
	awk -F= '/^CURRENT_IP=/ {print $2; exit}' "$STATE_FILE" 2>/dev/null || true
}

reconnect() {
	local failed_profile="${1:-$CURRENT_WG_PROFILE}"

	(
		flock -n 200 || {
			log "Recovery lock busy, skipping reconnect"
			exit 0
		}

		log "Recycling WireGuard tunnel..."

		if [[ -z "$failed_profile" ]]; then
			load_selected_server
			failed_profile="$CURRENT_WG_PROFILE"
		fi

		if server_pool_requested && [[ -x "$SERVER_MANAGER_SCRIPT" ]]; then
			timeout --kill-after=2s 3s "$SERVER_MANAGER_SCRIPT" mark-bad "$failed_profile" "port-forward-failures" >/dev/null 2>&1 || true
		fi

		PROTON_FORCE_RECONNECT=1 timeout --kill-after=5s 120s "$WG_UP_SCRIPT" "$INSTANCE"
		sleep 5
	) 200>"$RECOVERY_LOCK_FILE"
}

if [[ "$MODE" == "once" ]]; then
	log "Starting one-shot NAT-PMP refresh..."
else
	log "Starting WireGuard port forward loop..."
fi

proton_load_boot_id || {
	log "ERROR: Cannot read the kernel boot ID"
	exit 1
}
LAST_IP="$(load_state_ip)"
CURRENT_PORT="$(proton_lease_read || true)"
FAILURES=0
TRANSIENT_KEEPS=0
SYNCED_PORT=""

# One NAT-PMP renewal shared by both modes: reload the selected server, then
# refresh the current mapping or request a new one. Leaves IP empty when the
# tunnel has no address; otherwise sets PORT, empty when no mapping was granted.
renew_mapping() {
	load_selected_server
	PORT=""
	PUBLIC_IP=""
	IP="$(get_ip)"
	[[ -n "$IP" ]] || return 0

	if [[ "$IP" != "$LAST_IP" ]]; then
		log "VPN IP changed: ${LAST_IP:-unknown} -> $IP"
		LAST_IP="$IP"
		CURRENT_PORT=""
		SYNCED_PORT=""
		FAILURES=0
		TRANSIENT_KEEPS=0
	fi

	if [[ -n "$CURRENT_PORT" ]]; then
		log "Refreshing port $CURRENT_PORT..."
		OUT="$(refresh_port "$CURRENT_PORT" || true)"
	else
		log "Requesting new port..."
		OUT="$(request_port || true)"
	fi

	parse_natpmp_mapping "$OUT"
	PORT="$NATPMP_MAPPED_PORT"
	PUBLIC_IP="$NATPMP_PUBLIC_IP"
}

if [[ "$MODE" == "once" ]]; then
	renew_mapping

	if [[ -z "$IP" ]]; then
		log "No VPN IP; one-shot NAT-PMP refresh cannot run"
		exit 1
	fi

	if [[ -z "$PORT" ]]; then
		log "One-shot NAT-PMP refresh failed"
		if [[ -n "$OUT" ]]; then
			log "Last NAT-PMP output: ${OUT//$'\n'/; }"
		fi
		exit 1
	fi

	log "Got port: $PORT"
	if ! timeout --kill-after=2s "${QBT_SYNC_TIMEOUT_SECONDS}s" "$QBITTORRENT_SYNC_SCRIPT" "$INSTANCE"; then
		log "ERROR: qBittorrent port sync failed during one-shot NAT-PMP refresh"
		exit 1
	fi

	exit 0
fi

SYNC_PID=""
SYNC_TARGET_PORT=""
LAST_SYNC_STARTED=""
MARKED_CAPABLE=""
SYNC_FAILURE_STREAK=0
SYNC_RETRY_AT=0

# Collect a finished background sync. Only a successful sync records its port,
# so a failed sync is retried after a backoff.
reap_sync() {
	local backoff i

	[[ -n "$SYNC_PID" ]] || return 0
	kill -0 "$SYNC_PID" 2>/dev/null && return 0
	if wait "$SYNC_PID"; then
		SYNCED_PORT="$SYNC_TARGET_PORT"
		SYNC_FAILURE_STREAK=0
	else
		SYNCED_PORT=""
		SYNC_FAILURE_STREAK=$((SYNC_FAILURE_STREAK + 1))
		backoff="$QBT_SYNC_RETRY_BACKOFF_SECONDS"
		for ((i = 1; i < SYNC_FAILURE_STREAK && backoff > 0 && backoff < QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS; i++)); do
			backoff=$((backoff * 2))
		done
		if ((backoff > QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS)); then backoff="$QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS"; fi
		SYNC_RETRY_AT=$((SECONDS + backoff))
		log "WARNING: qBittorrent port sync failed ($SYNC_FAILURE_STREAK consecutive); retrying port $SYNC_TARGET_PORT in ${backoff}s"
	fi
	SYNC_PID=""
}

sync_due() {
	local port="$1"

	if [[ "$port" != "$SYNCED_PORT" || -z "$LAST_SYNC_STARTED" ]]; then
		[[ "$port" != "$SYNC_TARGET_PORT" ]] || ((SYNC_FAILURE_STREAK == 0 || SECONDS >= SYNC_RETRY_AT))
		return
	fi
	((SECONDS - LAST_SYNC_STARTED >= QBT_SYNC_DRIFT_INTERVAL_SECONDS))
}

# ---- Exit-IP DNSBL screen ----------------------------------------------------
# Non-qBittorrent containers egress through DOCKER_FALLBACK_INSTANCE's tunnel,
# so its public exit address is their shared identity. IRC networks refuse
# DNSBL-listed addresses; qBittorrent trackers do not. After a granted renewal
# and before its sync, the owner looks its exit address up through its own
# tunnel resolver; a listed exit's server is cooled down and reselected without
# forcing a reconnect. Lookups fail open, reselections are capped by a ledger
# that survives restarts, and nothing here runs under the lifecycle or NAT-PMP
# locks. The loop calls exit_dnsbl_gate with errexit suppressed: every step
# checks its own status, so no failure here can stop renewal.

EXIT_DNSBL_ACTIVE=0
EXIT_DNSBL_ROTATE=0
EXIT_DNSBL_REPORT_ONLY_REASON=""
EXIT_DNSBL_IP=""
EXIT_DNSBL_STATE=""
EXIT_DNSBL_ANSWER=""
EXIT_DNSBL_NEXT_LOOKUP=0
EXIT_DNSBL_DEFER_UNTIL=0
EXIT_DNSBL_DEFERRALS=0
EXIT_DNSBL_HOLDS=0
EXIT_DNSBL_NOTE=""
EXIT_DNSBL_ROTATED_FROM=""
EXIT_DNSBL_ROTATED=0
EXIT_DNSBL_WINDOW_COUNT=0

# Logs a condition once until a different one is noted or a lookup re-arms it.
exit_dnsbl_note() {
	local key="$1"
	shift
	[[ "$EXIT_DNSBL_NOTE" != "$key" ]] || return 0
	EXIT_DNSBL_NOTE="$key"
	log "$@"
}

# Decides once per loop process whether this instance screens its exit and
# whether a listing may rotate its server. An invalid setting or a missing dig
# disables the screen, never port forwarding.
exit_dnsbl_configure() {
	local setting rotate=0 zone_re='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'
	case "$EXIT_DNSBL_CHECK" in
	off)
		log "Exit DNSBL [$INSTANCE]: disabled (EXIT_DNSBL_CHECK=off)"
		return 0
		;;
	auto)
		if ! docker_fallback_vpn_routing_enabled || [[ "$INSTANCE" != "$DOCKER_FALLBACK_INSTANCE" ]]; then
			log "Exit DNSBL [$INSTANCE]: inactive; not the Docker IPv4 fallback owner (DOCKER_FALLBACK_INSTANCE=$DOCKER_FALLBACK_INSTANCE, DOCKER_FALLBACK_VPN_ROUTING=$DOCKER_FALLBACK_VPN_ROUTING)"
			return 0
		fi
		rotate=1
		;;
	log) ;;
	*)
		log "ERROR: Exit DNSBL [$INSTANCE]: EXIT_DNSBL_CHECK must be auto, log, or off; check disabled"
		return 0
		;;
	esac
	# Explicit ASCII classes: under a UTF-8 locale, regex ranges such as [0-9]
	# also match non-ASCII digits, which would then fail in arithmetic.
	for setting in EXIT_DNSBL_COOLDOWN_SECONDS EXIT_DNSBL_ROTATION_WINDOW_SECONDS; do
		if [[ ! "${!setting}" =~ ^[123456789][0123456789]{0,5}$ ]]; then
			log "ERROR: Exit DNSBL [$INSTANCE]: $setting must be an integer from 1 to 999999; check disabled"
			return 0
		fi
	done
	for setting in EXIT_DNSBL_RECHECK_SECONDS EXIT_DNSBL_RETRY_SECONDS EXIT_DNSBL_MAX_ROTATIONS; do
		if [[ ! "${!setting}" =~ ^(0|[123456789][0123456789]{0,5})$ ]]; then
			log "ERROR: Exit DNSBL [$INSTANCE]: $setting must be a non-negative integer; check disabled"
			return 0
		fi
	done
	EXIT_DNSBL_ZONE="${EXIT_DNSBL_ZONE%.}"
	EXIT_DNSBL_ZONE="${EXIT_DNSBL_ZONE,,}"
	if [[ "$EXIT_DNSBL_ZONE" == *[!abcdefghijklmnopqrstuvwxyz0123456789.-]* || ! "$EXIT_DNSBL_ZONE" =~ $zone_re ]]; then
		log "ERROR: Exit DNSBL [$INSTANCE]: EXIT_DNSBL_ZONE must be a DNS zone name; check disabled"
		return 0
	fi
	if [[ -z "${WG_TUNNEL_ADDRESS:-}" ]]; then
		log "WARNING: Exit DNSBL [$INSTANCE]: no tunnel address is derived (WG_ADDRESS_SUBNET unset); check disabled"
		return 0
	fi
	if ! command -v dig >/dev/null 2>&1; then
		log "WARNING: Exit DNSBL [$INSTANCE]: dig is not installed (Debian/Ubuntu package bind9-dnsutils); check disabled"
		return 0
	fi
	if ((!rotate)); then
		EXIT_DNSBL_REPORT_ONLY_REASON="EXIT_DNSBL_CHECK=$EXIT_DNSBL_CHECK"
	elif ((EXIT_DNSBL_MAX_ROTATIONS == 0)); then
		rotate=0
		EXIT_DNSBL_REPORT_ONLY_REASON="EXIT_DNSBL_MAX_ROTATIONS=0"
	elif ((PORT_LEASE_SECONDS - RENEW_BUDGET_SECONDS < EXIT_DNSBL_MIN_LEASE_SLACK_SECONDS + EXIT_DNSBL_RENEW_HEADROOM_SECONDS)); then
		# Less than the renewal headroom beyond the slack gate (below 8 seconds
		# the gate can never pass): whether a rotation starts would depend on how
		# fast each renewal and lookup finished, so report only.
		rotate=0
		EXIT_DNSBL_REPORT_ONLY_REASON="the lease timing leaves too little slack"
		log "WARNING: Exit DNSBL [$INSTANCE]: PORT_LEASE_SECONDS=$PORT_LEASE_SECONDS leaves $((PORT_LEASE_SECONDS - RENEW_BUDGET_SECONDS))s beyond the NAT-PMP renewal budget, but a rotation needs $((EXIT_DNSBL_MIN_LEASE_SLACK_SECONDS + EXIT_DNSBL_RENEW_HEADROOM_SECONDS))s; reporting listed exits only (lower NATPMP_TIMEOUT_SECONDS or NATPMP_LOCK_WAIT_SECONDS, or raise PORT_LEASE_SECONDS)"
	fi
	EXIT_DNSBL_ROTATE="$rotate"
	EXIT_DNSBL_ACTIVE=1
	if ((EXIT_DNSBL_ROTATE)); then
		log "Exit DNSBL [$INSTANCE]: active; $EXIT_DNSBL_ZONE via $NATPMP_GATEWAY on $VPN_INTERFACE, recheck ${EXIT_DNSBL_RECHECK_SECONDS}s; a listed exit is cooled down for ${EXIT_DNSBL_COOLDOWN_SECONDS}s and reselected (at most $EXIT_DNSBL_MAX_ROTATIONS per ${EXIT_DNSBL_ROTATION_WINDOW_SECONDS}s)"
	else
		log "Exit DNSBL [$INSTANCE]: active; $EXIT_DNSBL_ZONE via $NATPMP_GATEWAY on $VPN_INTERFACE, recheck ${EXIT_DNSBL_RECHECK_SECONDS}s; report only ($EXIT_DNSBL_REPORT_ONLY_REASON)"
	fi
}

# True for a public unicast IPv4 address. Private, CGNAT, loopback,
# link-local, multicast, and reserved space is never looked up.
exit_dnsbl_public_ipv4() {
	local a b
	is_ipv4_address "${1:-}" || return 1
	IFS=. read -r a b _ <<<"$1"
	a=$((10#$a))
	b=$((10#$b))
	((a != 0 && a != 10 && a != 127 && a < 224)) || return 1
	((!(a == 100 && b >= 64 && b <= 127) && !(a == 169 && b == 254))) || return 1
	((!(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168)))
}

# One A query for NAME through this tunnel's own resolver, sourced from the
# tunnel address. Sets EXIT_DNSBL_RESULT to clean (NXDOMAIN), listed (NOERROR
# whose A answers for NAME are all 127.0.0.N), or unknown (anything else), and
# EXIT_DNSBL_DETAIL to the answer codes or the failure.
exit_dnsbl_query() {
	local name="$1" src="${WG_TUNNEL_ADDRESS%%/*}" route="" output="" line status="" owner class type rdata codes="" rc=0
	local header_re='^;; ->>HEADER<<- opcode: [A-Z]+, status: ([A-Z]+),'
	EXIT_DNSBL_RESULT=unknown
	EXIT_DNSBL_DETAIL=""
	# The query name carries the exit address: never let it leave outside the tunnel.
	route="$(ip -4 route get "$NATPMP_GATEWAY" from "$src" 2>/dev/null)" || route=""
	if [[ " ${route//$'\n'/ } " != *" dev $VPN_INTERFACE "* ]]; then
		EXIT_DNSBL_DETAIL="resolver $NATPMP_GATEWAY is not routed through $VPN_INTERFACE from $src; not queried"
		return 0
	fi
	output="$(timeout --kill-after=1s 3s dig -r -4 -b "$src" "@$NATPMP_GATEWAY" +timeout=1 +tries=2 +ignore +noall +comments +answer "$name" A 2>&1)" || rc=$?
	if ((rc != 0)); then
		EXIT_DNSBL_DETAIL="dig exited $rc"
		return 0
	fi
	while IFS= read -r line; do
		if [[ "$line" =~ $header_re ]]; then
			status="${BASH_REMATCH[1]}"
			continue
		fi
		[[ -n "$line" && "$line" != ";"* ]] || continue
		read -r owner _ class type rdata _ <<<"$line"
		[[ "${owner,,}" == "${name,,}" && "$class" == IN && "$type" == A ]] || continue
		if [[ "$rdata" =~ ^127\.0\.0\.([123456789][0123456789]{0,2})$ ]] && ((BASH_REMATCH[1] <= 255)); then
			codes+="${codes:+,}$rdata"
		else
			EXIT_DNSBL_DETAIL="unexpected answer $rdata"
			return 0
		fi
	done <<<"$output"
	case "$status" in
	NXDOMAIN) EXIT_DNSBL_RESULT=clean ;;
	NOERROR)
		if [[ -n "$codes" ]]; then
			EXIT_DNSBL_RESULT=listed
			EXIT_DNSBL_DETAIL="$codes"
		else
			EXIT_DNSBL_DETAIL="NOERROR without an A answer"
		fi
		;;
	"") EXIT_DNSBL_DETAIL="no DNS response header" ;;
	*) EXIT_DNSBL_DETAIL="status $status" ;;
	esac
}

# Looks IP (the exit of PROFILE) up in EXIT_DNSBL_ZONE and caches the verdict.
# A listing counts only when the resolver also passes the RFC 5782 negative
# control (127.0.0.1 is never listed), so a resolver that answers every name
# cannot trigger rotations.
exit_dnsbl_lookup() {
	local ip="$1" profile="$2" a b c d codes
	IFS=. read -r a b c d <<<"$ip"
	EXIT_DNSBL_ROTATED_FROM=""
	EXIT_DNSBL_NOTE=""
	exit_dnsbl_query "$((10#$d)).$((10#$c)).$((10#$b)).$((10#$a)).${EXIT_DNSBL_ZONE}."
	if [[ "$EXIT_DNSBL_RESULT" == listed ]]; then
		codes="$EXIT_DNSBL_DETAIL"
		exit_dnsbl_query "1.0.0.127.${EXIT_DNSBL_ZONE}."
		if [[ "$EXIT_DNSBL_RESULT" == clean ]]; then
			EXIT_DNSBL_RESULT=listed
			EXIT_DNSBL_DETAIL="$codes"
		else
			EXIT_DNSBL_RESULT=unknown
			EXIT_DNSBL_DETAIL="the resolver failed the RFC 5782 control query (${EXIT_DNSBL_DETAIL:-listed})"
		fi
	fi
	case "$EXIT_DNSBL_RESULT" in
	clean)
		EXIT_DNSBL_STATE=clean
		EXIT_DNSBL_NEXT_LOOKUP=$((SECONDS + EXIT_DNSBL_RECHECK_SECONDS))
		log "Exit DNSBL [$INSTANCE]: exit $ip of $profile is not listed in $EXIT_DNSBL_ZONE; next check in ${EXIT_DNSBL_RECHECK_SECONDS}s"
		;;
	listed)
		EXIT_DNSBL_STATE=listed
		EXIT_DNSBL_ANSWER="$EXIT_DNSBL_DETAIL"
		EXIT_DNSBL_NEXT_LOOKUP=$((SECONDS + EXIT_DNSBL_RECHECK_SECONDS))
		EXIT_DNSBL_DEFER_UNTIL=$((SECONDS + EXIT_DNSBL_RETRY_SECONDS))
		EXIT_DNSBL_DEFERRALS=0
		EXIT_DNSBL_HOLDS=0
		log "WARNING: Exit DNSBL [$INSTANCE]: exit $ip of $profile is listed in $EXIT_DNSBL_ZONE ($EXIT_DNSBL_ANSWER)"
		;;
	*)
		EXIT_DNSBL_STATE=unknown
		EXIT_DNSBL_NEXT_LOOKUP=$((SECONDS + EXIT_DNSBL_RETRY_SECONDS))
		log "WARNING: Exit DNSBL [$INSTANCE]: lookup of exit $ip of $profile failed ($EXIT_DNSBL_DETAIL); failing open, retrying in ${EXIT_DNSBL_RETRY_SECONDS}s"
		;;
	esac
}

# Accepts the listed exit until its next lookup; its sync is no longer held.
exit_dnsbl_keep() {
	local reason="$1" delay="${2:-$EXIT_DNSBL_RECHECK_SECONDS}"
	EXIT_DNSBL_STATE=kept
	EXIT_DNSBL_NEXT_LOOKUP=$((SECONDS + delay))
	log "WARNING: Exit DNSBL [$INSTANCE]: keeping listed exit $EXIT_DNSBL_IP on $CURRENT_WG_PROFILE because $reason; next check in ${delay}s"
}

# A due rotation that cannot start now is retried on each renewal until
# EXIT_DNSBL_RETRY_SECONDS have passed since the listing was found.
exit_dnsbl_defer() {
	EXIT_DNSBL_DEFERRALS=$((EXIT_DNSBL_DEFERRALS + 1))
	exit_dnsbl_note "defer:$1" "Exit DNSBL [$INSTANCE]: rotation away from listed exit $EXIT_DNSBL_IP deferred: $1"
}

# True unless the live lease leaves less than EXIT_DNSBL_MIN_LEASE_SLACK_SECONDS
# before the next renewal must start, so a bounded mark-bad cannot delay it.
exit_dnsbl_lease_slack_ok() {
	local now
	proton_lease_read >/dev/null || return 0
	now="$(date +%s)" || return 0
	((PROTON_LEASE_EXPIRES_AT - now - RENEW_BUDGET_SECONDS >= EXIT_DNSBL_MIN_LEASE_SLACK_SECONDS))
}

# Sets EXIT_DNSBL_WINDOW_COUNT to the reselections recorded inside the window.
# Returns 1 when the ledger exists but cannot be read.
exit_dnsbl_ledger_count() {
	local now count
	EXIT_DNSBL_WINDOW_COUNT=0
	[[ -e "$EXIT_DNSBL_LEDGER_FILE" ]] || return 0
	now="$(date +%s)" || return 1
	count="$(awk -F '\t' -v cutoff="$((now - EXIT_DNSBL_ROTATION_WINDOW_SECONDS))" '$1 ~ /^[1-9][0-9]*$/ && $1 > cutoff { n++ } END { print n + 0 }' "$EXIT_DNSBL_LEDGER_FILE")" || return 1
	EXIT_DNSBL_WINDOW_COUNT="$count"
}

# Appends one reselection of PROFILE and prunes rows outside the window,
# atomically with mode 600. The ledger survives service restarts and is
# cleared at reboot.
exit_dnsbl_ledger_append() (
	local profile="$1" now temporary
	now="$(date +%s)" || exit 1
	umask 077
	temporary="$(mktemp "${EXIT_DNSBL_LEDGER_FILE}.XXXXXX")" || exit 1
	trap 'rm -f "$temporary"' EXIT
	if [[ -e "$EXIT_DNSBL_LEDGER_FILE" ]]; then
		awk -F '\t' -v cutoff="$((now - EXIT_DNSBL_ROTATION_WINDOW_SECONDS))" '$1 ~ /^[1-9][0-9]*$/ && $1 > cutoff' "$EXIT_DNSBL_LEDGER_FILE" >"$temporary" || exit 1
	fi
	printf '%s\t%s\n' "$now" "$profile" >>"$temporary" || exit 1
	mv -f "$temporary" "$EXIT_DNSBL_LEDGER_FILE" || exit 1
)

# Cools PROFILE down and runs one reselection without forcing a reconnect, so a
# selector with no alternative keeps the tunnel, lease, and port. Holds the
# recovery lock (as reconnect does) and the qBittorrent sync lock, so neither a
# healthcheck recovery nor any recreation is interrupted. Exit status: 0 wg-up
# finished, 73 tunnel or selection changed, 74 sync lock busy, 75 recovery lock
# busy, 76 cooldown not recorded, 77 ledger not written, 78 wg-up failed.
exit_dnsbl_rotate() (
	local profile="$1" generation="$2" current=""
	flock -n 200 || exit 75
	exec 201>"$QBT_SYNC_LOCK_FILE" || exit 74
	flock -n 201 || exit 74
	{ read -r current <"${STATE_DIR}/tunnel-generation"; } 2>/dev/null || true
	load_selected_server
	[[ -n "$current" && "$current" == "$generation" && "$CURRENT_WG_PROFILE" == "$profile" ]] || exit 73
	timeout --kill-after=2s "${EXIT_DNSBL_MARK_SECONDS}s" "$SERVER_MANAGER_SCRIPT" mark-bad "$profile" "$EXIT_DNSBL_REASON" "$EXIT_DNSBL_COOLDOWN_SECONDS" >/dev/null 2>&1 || exit 76
	exit_dnsbl_ledger_append "$profile" || exit 77
	log "Exit DNSBL [$INSTANCE]: cooled down $profile for ${EXIT_DNSBL_COOLDOWN_SECONDS}s ($EXIT_DNSBL_REASON); reselecting without forcing a reconnect (rotation $((EXIT_DNSBL_WINDOW_COUNT + 1))/$EXIT_DNSBL_MAX_ROTATIONS in ${EXIT_DNSBL_ROTATION_WINDOW_SECONDS}s)"
	PROTON_FORCE_RECONNECT=0 timeout --kill-after=5s 120s "$WG_UP_SCRIPT" "$INSTANCE" || exit 78
) 200>"$RECOVERY_LOCK_FILE"

# Acts on a listed exit: keeps it when rotation is off, impossible, or over
# budget; defers while a sync, a lock, or the lease slack is in the way; or
# rotates. Sets EXIT_DNSBL_ROTATED=1 when the tunnel was replaced.
exit_dnsbl_act() {
	local ip="$1" profile="$2" generation="$3" status=0 after=""
	if ((!EXIT_DNSBL_ROTATE)); then
		exit_dnsbl_keep "rotation is off ($EXIT_DNSBL_REPORT_ONLY_REASON)"
		return 0
	fi
	if ! server_pool_requested || [[ ! -x "$SERVER_MANAGER_SCRIPT" ]]; then
		exit_dnsbl_keep "no server pool is available to rotate through"
		return 0
	fi
	if ((EXIT_DNSBL_DEFERRALS > 0 && SECONDS >= EXIT_DNSBL_DEFER_UNTIL)); then
		exit_dnsbl_keep "the rotation stayed deferred" "$EXIT_DNSBL_RETRY_SECONDS"
		return 0
	fi
	if ! exit_dnsbl_ledger_count; then
		log "ERROR: Exit DNSBL [$INSTANCE]: cannot read $EXIT_DNSBL_LEDGER_FILE; not rotating without a durable budget"
		exit_dnsbl_keep "the rotation ledger is unreadable"
		return 0
	fi
	if ((EXIT_DNSBL_WINDOW_COUNT >= EXIT_DNSBL_MAX_ROTATIONS)); then
		exit_dnsbl_keep "the rotation budget is spent ($EXIT_DNSBL_WINDOW_COUNT in ${EXIT_DNSBL_ROTATION_WINDOW_SECONDS}s)"
		return 0
	fi
	if [[ -n "$SYNC_PID" ]]; then
		exit_dnsbl_defer "a qBittorrent sync is running"
		return 0
	fi
	if ! exit_dnsbl_lease_slack_ok; then
		exit_dnsbl_defer "too little lease slack before the next renewal"
		return 0
	fi
	exit_dnsbl_rotate "$profile" "$generation" || status=$?
	case "$status" in
	0 | 78) ;;
	73)
		EXIT_DNSBL_STATE=""
		log "Exit DNSBL [$INSTANCE]: the tunnel or selection changed before rotating away from $ip; re-screening on the next renewal"
		return 0
		;;
	74)
		exit_dnsbl_defer "a qBittorrent sync holds the sync lock"
		return 0
		;;
	75)
		exit_dnsbl_defer "the recovery lock is busy"
		return 0
		;;
	76)
		exit_dnsbl_defer "the cooldown could not be recorded"
		return 0
		;;
	77)
		log "ERROR: Exit DNSBL [$INSTANCE]: could not record the rotation in $EXIT_DNSBL_LEDGER_FILE; not reconnecting"
		exit_dnsbl_keep "the rotation ledger is not writable" "$EXIT_DNSBL_RETRY_SECONDS"
		return 0
		;;
	*)
		exit_dnsbl_defer "the recovery lock could not be opened (status $status)"
		return 0
		;;
	esac
	{ read -r after <"${STATE_DIR}/tunnel-generation"; } 2>/dev/null || true
	if [[ "$after" != "$generation" ]]; then
		# wg-up replaced or removed the tunnel and deleted its lease.
		EXIT_DNSBL_ROTATED=1
		EXIT_DNSBL_ROTATED_FROM="$ip"
		if ((status == 78)); then
			log "ERROR: Exit DNSBL [$INSTANCE]: reselection away from listed exit $ip failed after the tunnel changed; the next renewal recovers the tunnel"
		else
			load_selected_server
			log "Exit DNSBL [$INSTANCE]: left listed exit $ip of $profile; now on $CURRENT_WG_PROFILE, requesting a new port"
		fi
	elif ((status == 78)); then
		log "ERROR: Exit DNSBL [$INSTANCE]: reselection away from listed exit $ip failed; renewal continues on the current tunnel"
		exit_dnsbl_keep "the reselection failed" "$EXIT_DNSBL_RETRY_SECONDS"
	else
		exit_dnsbl_keep "the selector has no other server available"
	fi
}

# Screens the exit of the renewal just granted, before its qBittorrent sync.
exit_dnsbl_gate() {
	local ip="$PUBLIC_IP" profile="$CURRENT_WG_PROFILE" generation=""
	if ! exit_dnsbl_public_ipv4 "$ip"; then
		exit_dnsbl_note no-public-ip "WARNING: Exit DNSBL [$INSTANCE]: the NAT-PMP reply carried no usable public IPv4 address; not screening"
		return 0
	fi
	{ read -r generation <"${STATE_DIR}/tunnel-generation"; } 2>/dev/null || true
	[[ -n "$generation" ]] || return 0
	if [[ "$ip" != "$EXIT_DNSBL_IP" ]]; then
		EXIT_DNSBL_IP="$ip"
		EXIT_DNSBL_STATE=""
	elif [[ "$EXIT_DNSBL_STATE" == listed && "$ip" == "$EXIT_DNSBL_ROTATED_FROM" ]]; then
		exit_dnsbl_keep "the reselection returned to it"
		return 0
	fi
	if [[ -z "$EXIT_DNSBL_STATE" ]] || { [[ "$EXIT_DNSBL_STATE" != listed ]] && ((SECONDS >= EXIT_DNSBL_NEXT_LOOKUP)); }; then
		exit_dnsbl_lookup "$ip" "$profile"
	fi
	[[ "$EXIT_DNSBL_STATE" == listed ]] || return 0
	exit_dnsbl_act "$ip" "$profile" "$generation"
}

# Holds this renewal's sync while a listed exit's rotation is pending, for at
# most EXIT_DNSBL_SYNC_HOLD_RENEWALS renewals; after that the sync proceeds.
exit_dnsbl_holds_sync() {
	((EXIT_DNSBL_ACTIVE)) || return 1
	[[ "$EXIT_DNSBL_STATE" == listed ]] || return 1
	((EXIT_DNSBL_HOLDS < EXIT_DNSBL_SYNC_HOLD_RENEWALS)) || return 1
	EXIT_DNSBL_HOLDS=$((EXIT_DNSBL_HOLDS + 1))
	log "Exit DNSBL [$INSTANCE]: holding the qBittorrent sync of port $PORT while the rotation away from listed exit $EXIT_DNSBL_IP is pending (${EXIT_DNSBL_HOLDS}/${EXIT_DNSBL_SYNC_HOLD_RENEWALS})"
}

cleanup_loop() {
	if [[ -n "$SYNC_PID" ]]; then
		kill -TERM "$SYNC_PID" 2>/dev/null || true
		wait "$SYNC_PID" 2>/dev/null || true
	fi
}
trap cleanup_loop EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
exit_dnsbl_configure

while true; do
	ITERATION_STARTED="$SECONDS"
	renew_mapping

	if [[ -z "$IP" ]]; then
		log "No VPN IP, reconnecting..."
		reconnect "$CURRENT_WG_PROFILE"
		sleep "$CHECK_INTERVAL"
		continue
	fi

	if [[ -n "$PORT" ]]; then
		log "Got port: $PORT"
		CURRENT_PORT="$PORT"
		# Record capability once per profile and port; a call dropped by the
		# server manager's timeout is retried on the next renewal.
		if server_pool_requested && [[ -x "$SERVER_MANAGER_SCRIPT" && "$MARKED_CAPABLE" != "$CURRENT_WG_PROFILE:$PORT" ]]; then
			if timeout --kill-after=2s 3s "$SERVER_MANAGER_SCRIPT" mark-capable "$CURRENT_WG_PROFILE" "$PORT" >/dev/null 2>&1; then
				MARKED_CAPABLE="$CURRENT_WG_PROFILE:$PORT"
			fi
		fi
		reap_sync
		EXIT_DNSBL_ROTATED=0
		if ((EXIT_DNSBL_ACTIVE)); then
			exit_dnsbl_gate || true
		fi
		if ((EXIT_DNSBL_ROTATED)); then
			# The listed exit's lease went with its tunnel and is never synced;
			# the next renewal requests a port on the new tunnel.
			LAST_IP=""
		elif [[ -z "$SYNC_PID" ]] && sync_due "$PORT" && ! exit_dnsbl_holds_sync; then
			timeout --kill-after=2s "${QBT_SYNC_TIMEOUT_SECONDS}s" "$QBITTORRENT_SYNC_SCRIPT" "$INSTANCE" &
			SYNC_PID=$!
			SYNC_TARGET_PORT="$PORT"
			LAST_SYNC_STARTED="$SECONDS"
		fi
		FAILURES=0
		TRANSIENT_KEEPS=0
	else
		FAILURES=$((FAILURES + 1))
		log "Port request failed ($FAILURES/$MAX_FAILURES)"
		if [[ -n "$OUT" ]]; then
			log "Last NAT-PMP output: ${OUT//$'\n'/; }"
		fi
		CURRENT_PORT=""

		if ((FAILURES >= MAX_FAILURES)); then
			if server_pool_requested && [[ -x "$SERVER_MANAGER_SCRIPT" ]] &&
				profile_is_known_capable "$CURRENT_WG_PROFILE" &&
				((TRANSIENT_KEEPS < PROVEN_TRANSIENT_MAX_KEEPS)); then
				# Fix A: this server has already proven it can forward a port.
				# Intermittent NAT-PMP timeouts here are almost always a
				# transient Proton hiccup rather than a dead tunnel (the
				# WireGuard interface stays up). Reselecting a different server
				# would change the forwarded port and force qBittorrent's
				# published port -- and therefore its container -- to be
				# recreated. Keep the tunnel and retry in place so the port
				# stays stable.
				TRANSIENT_KEEPS=$((TRANSIENT_KEEPS + 1))
				log "Profile $CURRENT_WG_PROFILE previously forwarded successfully; keeping tunnel and retrying in place (transient NAT-PMP failure ${TRANSIENT_KEEPS}/${PROVEN_TRANSIENT_MAX_KEEPS})"
				CURRENT_PORT="$(proton_lease_read || true)"
				FAILURES=0
			else
				if server_pool_requested && [[ -x "$SERVER_MANAGER_SCRIPT" ]]; then
					# Record a consecutive port-forward incapability strike.
					# The server manager evicts a profile from the pool once it
					# accumulates PF_INCAPABLE_STRIKE_THRESHOLD consecutive
					# strikes (adds it to the incapable list and deletes its
					# pool config). Proven-good servers are never evicted this
					# way; the server manager cools them down instead.
					timeout --kill-after=2s 3s "$SERVER_MANAGER_SCRIPT" mark-incapable-attempt "$CURRENT_WG_PROFILE" "natpmp-timeout" >/dev/null 2>&1 || true
				fi
				log "Too many failures on ${CURRENT_WG_PROFILE:-$WG_PROFILE} -> reconnecting tunnel"
				reconnect "$CURRENT_WG_PROFILE"
				FAILURES=0
				LAST_IP=""
				TRANSIENT_KEEPS=0
			fi
		fi
	fi

	RENEW_DELAY=$((ITERATION_STARTED + RENEW_INTERVAL_SECONDS - SECONDS))
	if proton_lease_read >/dev/null; then
		LEASE_DELAY=$((PROTON_LEASE_EXPIRES_AT - $(date +%s) - RENEW_BUDGET_SECONDS))
		if ((LEASE_DELAY < RENEW_DELAY)); then RENEW_DELAY="$LEASE_DELAY"; fi
	fi
	if ((RENEW_DELAY > 0)); then sleep "$RENEW_DELAY"; fi
done
