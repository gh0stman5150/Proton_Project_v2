#!/usr/bin/env bats

load common-stubs

export BATS_TEST_TIMEOUT=15

setup() {
  TEST_TMPDIR="${BATS_TEST_TMPDIR:-$BATS_TMPDIR}"
  TMPBIN="$TEST_TMPDIR/bin"
  export STATE_DIR="$TEST_TMPDIR/state"
  export PROTON_INSTANCE_ROOT="$TEST_TMPDIR/instances"
  export PROTON_COMMON_ENV="$TEST_TMPDIR/proton-common.env"
  export PROTON_PORT_FORWARD_ENV="$TEST_TMPDIR/proton-port-forward.env"
  export STATE_FILE="$STATE_DIR/proton-port.state"
  export SERVER_SELECTION_FILE="$STATE_DIR/current-server.env"
  export RECOVERY_LOCK_FILE="$STATE_DIR/recovery.lock"
  export PF_CAPABLE_PROFILES_FILE="$TEST_TMPDIR/pf-capable.tsv"
  export PF_INCAPABLE_PROFILES_FILE="$TEST_TMPDIR/pf-incapable.tsv"
  export WG_POOL_DIR="$TEST_TMPDIR/pool"
  export SERVER_POOL_ENABLED=on
  export CHECK_INTERVAL=45
  export MAX_FAILURES=1
  export NATPMP_TIMEOUT_SECONDS=1
  export PATH="$TMPBIN:$PATH"
  export SERVER_MANAGER_LOG="$TEST_TMPDIR/server-manager.log"
  export WG_UP_SCRIPT="$TEST_TMPDIR/wg-up.sh"
  export SERVER_MANAGER_SCRIPT="$TEST_TMPDIR/server-manager.sh"

  mkdir -p "$TMPBIN" "$STATE_DIR" "$WG_POOL_DIR" "$PROTON_INSTANCE_ROOT/sonarr"
  : > "$PROTON_COMMON_ENV"
  : > "$PROTON_PORT_FORWARD_ENV"
  printf 'fixture-generation\n' > "$STATE_DIR/tunnel-generation"

  cat > "$PROTON_INSTANCE_ROOT/sonarr/proton.env" <<EOF
STATE_DIR=$STATE_DIR
STATE_FILE=$STATE_FILE
SERVER_SELECTION_FILE=$SERVER_SELECTION_FILE
RECOVERY_LOCK_FILE=$RECOVERY_LOCK_FILE
WG_POOL_DIR=$WG_POOL_DIR
WG_ADDRESS_SUBNET=2
EOF
  append_manifest_routing sonarr "$PROTON_INSTANCE_ROOT/sonarr/proton.env"

  cat > "$PROTON_INSTANCE_ROOT/sonarr/qbittorrent.env" <<'EOF'
QBITTORRENT_URL=http://127.0.0.1:8083
QBITTORRENT_USER=test
QBITTORRENT_PASS=test
EOF

  cat > "$SERVER_SELECTION_FILE" <<EOF
SELECTED_WG_PROFILE=wg-good
SELECTED_CONFIG=$TEST_TMPDIR/wg-good.conf
EOF

  stub_systemd_cat

  stub_command flock 'exit 0'

  cat > "$TMPBIN/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-4" && "$2" == "addr" && "$3" == "show" ]]; then
  printf '3: %s\n    inet 10.2.0.2/32 scope global %s\n' "$4" "$4"
  exit 0
fi
exit 1
EOF
  chmod +x "$TMPBIN/ip"

  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${SELECTION_REWRITE_FILE:-}" && -n "${SELECTION_REWRITE_PROFILE:-}" && -n "${SELECTION_REWRITE_DONE_FILE:-}" && ! -f "$SELECTION_REWRITE_DONE_FILE" ]]; then
  cat > "$SELECTION_REWRITE_FILE" <<EOF2
SELECTED_WG_PROFILE=$SELECTION_REWRITE_PROFILE
SELECTED_CONFIG=$SELECTION_REWRITE_PROFILE.conf
EOF2
  touch "$SELECTION_REWRITE_DONE_FILE"
fi
exit 1
EOF
  chmod +x "$TMPBIN/natpmpc"

  cat > "$TMPBIN/timeout" <<'EOF'
#!/usr/bin/env bash
while [[ "$1" == --* ]]; do shift; done
shift
exec "$@"
EOF
  chmod +x "$TMPBIN/timeout"

  # No test may reach the host's dig or the live 10.2.0.1 tunnel resolver.
  stub_command dig 'printf "%s\n" "$*" >> "$STATE_DIR/dig.log"; exit 9'

  cat > "$SERVER_MANAGER_SCRIPT" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SERVER_MANAGER_LOG"
EOF
  chmod +x "$SERVER_MANAGER_SCRIPT"

  cat > "$WG_UP_SCRIPT" <<'EOF'
#!/usr/bin/env bash
exit 42
EOF
  chmod +x "$WG_UP_SCRIPT"

  export QBITTORRENT_SYNC_SCRIPT="$TEST_TMPDIR/qb-sync.sh"
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$QBITTORRENT_SYNC_SCRIPT"
}

@test "proven port-forward profiles are retried in place without reselect after transient failures" {
  printf 'wg-good\t1\t45678\n' > "$PF_CAPABLE_PROFILES_FILE"

  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
count_file="${NATPMP_COUNT_FILE:?}"
n=0
[[ -f "$count_file" ]] && n="$(cat "$count_file")"
n=$((n + 1))
echo "$n" > "$count_file"
# Fail the first NAT-PMP window (udp+tcp), then forward successfully.
if (( n <= 1 )); then
  exit 1
fi
if [[ "${4:-}" == "udp" ]]; then
  printf 'Mapped public port 45678 protocol udp lifetime 60\n'
  exit 0
fi
printf 'Mapped public port 45678 protocol tcp lifetime 60\n'
exit 0
EOF
  chmod +x "$TMPBIN/natpmpc"

  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
kill -TERM "$PPID"
exit 0
EOF
  chmod +x "$QBITTORRENT_SYNC_SCRIPT"

  run env \
    STATE_DIR="$STATE_DIR" \
    STATE_FILE="$STATE_FILE" \
    SERVER_SELECTION_FILE="$SERVER_SELECTION_FILE" \
    RECOVERY_LOCK_FILE="$RECOVERY_LOCK_FILE" \
    PF_CAPABLE_PROFILES_FILE="$PF_CAPABLE_PROFILES_FILE" \
    PF_INCAPABLE_PROFILES_FILE="$PF_INCAPABLE_PROFILES_FILE" \
    WG_POOL_DIR="$WG_POOL_DIR" \
    SERVER_POOL_ENABLED="$SERVER_POOL_ENABLED" \
    CHECK_INTERVAL=0 \
    MAX_FAILURES="$MAX_FAILURES" \
    NATPMP_TIMEOUT_SECONDS="$NATPMP_TIMEOUT_SECONDS" \
    WG_UP_SCRIPT="$WG_UP_SCRIPT" \
    QBITTORRENT_SYNC_SCRIPT="$QBITTORRENT_SYNC_SCRIPT" \
    SERVER_MANAGER_SCRIPT="$SERVER_MANAGER_SCRIPT" \
    SERVER_MANAGER_LOG="$SERVER_MANAGER_LOG" \
    NATPMP_COUNT_FILE="$TEST_TMPDIR/natpmp.count" \
    bash ./proton-port-forward-safe.sh sonarr

  [ "$status" -eq 143 ]
  grep -F 'mark-capable wg-good 45678' "$SERVER_MANAGER_LOG"
  run grep -F 'mark-bad wg-good' "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  run grep -F 'mark-incapable-attempt wg-good' "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
}

@test "unproven port-forward profiles are marked incapable after repeated failures" {
  run env \
    STATE_DIR="$STATE_DIR" \
    STATE_FILE="$STATE_FILE" \
    SERVER_SELECTION_FILE="$SERVER_SELECTION_FILE" \
    RECOVERY_LOCK_FILE="$RECOVERY_LOCK_FILE" \
    PF_CAPABLE_PROFILES_FILE="$PF_CAPABLE_PROFILES_FILE" \
    PF_INCAPABLE_PROFILES_FILE="$PF_INCAPABLE_PROFILES_FILE" \
    WG_POOL_DIR="$WG_POOL_DIR" \
    SERVER_POOL_ENABLED="$SERVER_POOL_ENABLED" \
    CHECK_INTERVAL="$CHECK_INTERVAL" \
    MAX_FAILURES="$MAX_FAILURES" \
    NATPMP_TIMEOUT_SECONDS="$NATPMP_TIMEOUT_SECONDS" \
    WG_UP_SCRIPT="$WG_UP_SCRIPT" \
    SERVER_MANAGER_SCRIPT="$SERVER_MANAGER_SCRIPT" \
    SERVER_MANAGER_LOG="$SERVER_MANAGER_LOG" \
    bash ./proton-port-forward-safe.sh sonarr

  [ "$status" -eq 42 ]
  grep -F 'mark-incapable-attempt wg-good natpmp-timeout' "$SERVER_MANAGER_LOG"
  grep -F 'mark-bad wg-good port-forward-failures' "$SERVER_MANAGER_LOG"
}

@test "reconnect cools down the profile that failed even if selection state changes mid-loop" {
  run env \
    STATE_DIR="$STATE_DIR" \
    STATE_FILE="$STATE_FILE" \
    SERVER_SELECTION_FILE="$SERVER_SELECTION_FILE" \
    RECOVERY_LOCK_FILE="$RECOVERY_LOCK_FILE" \
    PF_CAPABLE_PROFILES_FILE="$PF_CAPABLE_PROFILES_FILE" \
    PF_INCAPABLE_PROFILES_FILE="$PF_INCAPABLE_PROFILES_FILE" \
    WG_POOL_DIR="$WG_POOL_DIR" \
    SERVER_POOL_ENABLED="$SERVER_POOL_ENABLED" \
    CHECK_INTERVAL="$CHECK_INTERVAL" \
    MAX_FAILURES="$MAX_FAILURES" \
    NATPMP_TIMEOUT_SECONDS="$NATPMP_TIMEOUT_SECONDS" \
    WG_UP_SCRIPT="$WG_UP_SCRIPT" \
    SERVER_MANAGER_SCRIPT="$SERVER_MANAGER_SCRIPT" \
    SERVER_MANAGER_LOG="$SERVER_MANAGER_LOG" \
    SELECTION_REWRITE_FILE="$SERVER_SELECTION_FILE" \
    SELECTION_REWRITE_PROFILE=wg-stale \
    SELECTION_REWRITE_DONE_FILE="$TEST_TMPDIR/selection-rewrite.done" \
    bash ./proton-port-forward-safe.sh sonarr

  [ "$status" -eq 42 ]
  grep -F 'mark-bad wg-good port-forward-failures' "$SERVER_MANAGER_LOG"
  run grep -F 'mark-bad wg-stale port-forward-failures' "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
}

@test "post-reconnect port-forward success is attributed to the newly selected profile" {
  cat > "$SERVER_SELECTION_FILE" <<EOF
SELECTED_WG_PROFILE=wg-old
SELECTED_CONFIG=$TEST_TMPDIR/wg-old.conf
EOF

  printf 'wg-old\t1\t45678\n' > "$PF_CAPABLE_PROFILES_FILE"

  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
if [[ -f "${RECONNECTED_MARKER:-}" ]]; then
  if [[ "${4:-}" == "udp" ]]; then
    printf 'Mapped public port 45678 protocol udp lifetime 60\n'
    exit 0
  fi
  if [[ "${4:-}" == "tcp" ]]; then
    printf 'Mapped public port 45678 protocol tcp lifetime 60\n'
    exit 0
  fi
fi

exit 1
EOF
  chmod +x "$TMPBIN/natpmpc"

  cat > "$WG_UP_SCRIPT" <<'EOF'
#!/usr/bin/env bash
cat > "$SERVER_SELECTION_FILE" <<EOF2
SELECTED_WG_PROFILE=wg-new
SELECTED_CONFIG=$TEST_TMPDIR/wg-new.conf
EOF2
touch "$RECONNECTED_MARKER"
exit 0
EOF
  chmod +x "$WG_UP_SCRIPT"

  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
kill -TERM "$PPID"
exit 0
EOF
  chmod +x "$QBITTORRENT_SYNC_SCRIPT"

  run env \
    STATE_DIR="$STATE_DIR" \
    STATE_FILE="$STATE_FILE" \
    SERVER_SELECTION_FILE="$SERVER_SELECTION_FILE" \
    RECOVERY_LOCK_FILE="$RECOVERY_LOCK_FILE" \
    PF_CAPABLE_PROFILES_FILE="$PF_CAPABLE_PROFILES_FILE" \
    PF_INCAPABLE_PROFILES_FILE="$PF_INCAPABLE_PROFILES_FILE" \
    WG_POOL_DIR="$WG_POOL_DIR" \
    SERVER_POOL_ENABLED="$SERVER_POOL_ENABLED" \
    CHECK_INTERVAL=0 \
    MAX_FAILURES="$MAX_FAILURES" \
    NATPMP_TIMEOUT_SECONDS="$NATPMP_TIMEOUT_SECONDS" \
    WG_UP_SCRIPT="$WG_UP_SCRIPT" \
    QBITTORRENT_SYNC_SCRIPT="$QBITTORRENT_SYNC_SCRIPT" \
    SERVER_MANAGER_SCRIPT="$SERVER_MANAGER_SCRIPT" \
    SERVER_MANAGER_LOG="$SERVER_MANAGER_LOG" \
    RECONNECTED_MARKER="$TEST_TMPDIR/reconnected" \
    TEST_TMPDIR="$TEST_TMPDIR" \
    bash ./proton-port-forward-safe.sh sonarr

  [ "$status" -eq 143 ]
  grep -F 'mark-bad wg-old port-forward-failures' "$SERVER_MANAGER_LOG"
  grep -F 'mark-capable wg-new 45678' "$SERVER_MANAGER_LOG"
  run grep -F 'mark-capable wg-old 45678' "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
}

@test "lease duration must leave time for both bounded renewal requests" {
  run env PORT_LEASE_SECONDS=10 bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 1 ]
  [[ "$output" == *"renewal budget"* ]]
  [ ! -f "$STATE_FILE" ]
}

@test "loop schedules the next attempt within the default lease renewal budget" {
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
printf 'Mapped public port 45678 protocol %s lifetime 60\n' "$4"
EOF
  cat > "$TMPBIN/sleep" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" > "$STATE_DIR/delay"
exit 42
EOF
  chmod +x "$TMPBIN/sleep"
  run env NATPMP_TIMEOUT_SECONDS=15 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(cat "$STATE_DIR/delay")" -le 16 ]
  [ -f "$STATE_FILE" ]
}

@test "one-shot publication requires matching protocols and a usable granted lifetime" {
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$4" >> "$STATE_DIR/requests"
if [[ "$4" == udp && "${REPLY_CASE:-}" == udp-failure ]]; then exit 1; fi
port=45678
lifetime=60
if [[ "$4" == tcp ]]; then
  case "${REPLY_CASE:-}" in
    mismatch) port=45679 ;;
    expired) lifetime=1 ;;
    malformed) lifetime=invalid ;;
    generation) printf 'new-generation\n' > "$STATE_DIR/tunnel-generation" ;;
    shorter) lifetime=30 ;;
  esac
fi
printf 'Mapped public port %s protocol %s to local port 1 lifetime %s\n' "$port" "$4" "$lifetime"
EOF
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
touch "$STATE_DIR/synced"
EOF
  for reply in udp-failure mismatch expired malformed generation; do
    printf 'previous-state\n' > "$STATE_FILE"
    : > "$STATE_DIR/requests"
    run env REPLY_CASE="$reply" bash ./proton-port-forward-safe.sh sonarr once
    [ "$status" -eq 1 ]
    [ "$(cat "$STATE_FILE")" = previous-state ]
    [ ! -f "$STATE_DIR/synced" ]
    if [[ "$reply" == udp-failure ]]; then
      [ "$(cat "$STATE_DIR/requests")" = udp ]
    fi
  done
  before="$(date +%s)"
  run env REPLY_CASE=shorter bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 0 ]
  expiry="$(awk -F= '$1 == "LEASE_EXPIRES_AT" {print $2}' "$STATE_FILE")"
  [ "$expiry" -ge "$((before + 30))" ]
  [ "$expiry" -le "$(( $(date +%s) + 30 ))" ]
  [ "$(stat -c %a "$STATE_FILE")" = 600 ]
  [ -f "$STATE_DIR/synced" ]
  run bash -c 'source ./proton-instance-common.sh; proton_lease_read'
  [ "$status" -eq 0 ]
  [ "$output" = 45678 ]
}

@test "one-shot renewal loads the selected server once" {
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
printf 'Mapped public port 45678 protocol %s lifetime 60\n' "$4"
EOF
  cat > "$SERVER_SELECTION_FILE" <<EOF
printf 'loaded\n' >> "$TEST_TMPDIR/selection-loads"
SELECTED_WG_PROFILE=wg-good
EOF

  run bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$TEST_TMPDIR/selection-loads")" -eq 1 ]
}

@test "repeated one-shot renewal preserves generation port and change timestamp" {
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
printf 'Mapped public port 45678 protocol %s lifetime 60\n' "$4"
EOF
  run bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 0 ]
  sed -i 's/^PORT_CHANGED_AT=.*/PORT_CHANGED_AT=100/' "$STATE_FILE"

  run bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 0 ]
  grep -Fx 'CURRENT_PORT=45678' "$STATE_FILE"
  grep -Fx 'LEASE_GENERATION=fixture-generation' "$STATE_FILE"
  grep -Fx 'PORT_CHANGED_AT=100' "$STATE_FILE"
  run bash -c 'source ./proton-instance-common.sh; proton_lease_read'
  [ "$status" -eq 0 ]
  [ "$output" = 45678 ]
}

@test "a busy lifecycle or NAT-PMP writer lock prevents publication" {
  rm "$TMPBIN/flock"
  for lock in lifecycle natpmp; do
    exec {lock_fd}>"$STATE_DIR/$lock.lock"
    flock "$lock_fd"
    run env NATPMP_LOCK_WAIT_SECONDS=0 bash ./proton-port-forward-safe.sh sonarr once
    [ "$status" -eq 1 ]
    [ ! -f "$STATE_FILE" ]
    flock -u "$lock_fd"
    exec {lock_fd}>&-
  done
}

@test "renewals continue during slow sync and shutdown terminates the owned sync group" {
  rm "$TMPBIN/timeout" "$TMPBIN/flock"
  mkfifo "$STATE_DIR/ready" "$STATE_DIR/blocked"
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$4" >> "$STATE_DIR/requests"
printf 'Mapped public port 45678 protocol %s lifetime 60\n' "$4"
EOF
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
printf 'sync\n' >> "$STATE_DIR/sync-count"
trap 'touch "$STATE_DIR/terminated"; exit 0' TERM
exec 7<>"$STATE_DIR/blocked"
printf 'ready\n' > "$STATE_DIR/ready"
read -r -t 10 -u 7 ignored
EOF
  cat > "$TMPBIN/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ ! -f "$STATE_DIR/started" ]]; then
  read -r ready < "$STATE_DIR/ready"
  touch "$STATE_DIR/started"
fi
count="$(wc -l < "$STATE_DIR/requests")"
if ((count >= 6)); then exit 42; fi
EOF
  chmod +x "$TMPBIN/sleep"
  run bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 1 ]
  [ -f "$STATE_DIR/terminated" ]
  run bash -c 'source ./proton-instance-common.sh; proton_lease_read'
  [ "$status" -eq 0 ]
}

write_renewal_loop_stubs() {
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
port=45678
if [[ -n "${PORT_CHANGE_AFTER:-}" && -f "$STATE_DIR/iterations" ]] && (( $(cat "$STATE_DIR/iterations") >= PORT_CHANGE_AFTER )); then
  port=45679
fi
printf 'Mapped public port %s protocol %s lifetime 60\n' "$port" "$4"
EOF
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
count="$(( $(wc -l < "$STATE_DIR/sync-count" 2>/dev/null || echo 0) + 1 ))"
printf 'sync\n' >> "$STATE_DIR/sync-count"
touch "$STATE_DIR/sync-done"
if (( count <= ${SYNC_FAILURES:-0} )); then exit 1; fi
exit 0
EOF
  # Each renewal ends in sleep: wait for any started sync to finish, then stop
  # the loop after ITERATIONS renewals.
  cat > "$TMPBIN/sleep" <<'EOF'
#!/usr/bin/env bash
n="$(( $(cat "$STATE_DIR/iterations" 2>/dev/null || echo 0) + 1 ))"
printf '%s\n' "$n" > "$STATE_DIR/iterations"
if [[ -f "$STATE_DIR/sync-count" ]]; then
  for _ in $(seq 100); do
    [[ -f "$STATE_DIR/sync-done" ]] && break
    command -p sleep 0.05
  done
fi
if (( n >= ITERATIONS )); then exit 42; fi
EOF
  chmod +x "$TMPBIN/sleep" "$TMPBIN/natpmpc" "$QBITTORRENT_SYNC_SCRIPT"
}

@test "unchanged renewals sync qBittorrent and mark capability once" {
  write_renewal_loop_stubs
  run env ITERATIONS=5 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 1 ]
  [ "$(grep -c '^mark-capable wg-good 45678$' "$SERVER_MANAGER_LOG")" -eq 1 ]
}

@test "a changed port syncs qBittorrent and marks the new port capable" {
  write_renewal_loop_stubs
  run env ITERATIONS=5 PORT_CHANGE_AFTER=2 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 2 ]
  grep -Fx 'mark-capable wg-good 45678' "$SERVER_MANAGER_LOG"
  grep -Fx 'mark-capable wg-good 45679' "$SERVER_MANAGER_LOG"
}

@test "a failed sync is retried on a later renewal with the same port" {
  write_renewal_loop_stubs
  run env ITERATIONS=5 SYNC_FAILURES=1 QBT_SYNC_RETRY_BACKOFF_SECONDS=0 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 2 ]
}

@test "a failed sync waits out its backoff before retrying the same port" {
  write_renewal_loop_stubs
  stub_systemd_cat '$STATE_DIR/journal.log'
  run env ITERATIONS=5 SYNC_FAILURES=1 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 1 ]
  grep -F 'qBittorrent port sync failed (1 consecutive); retrying port 45678 in 30s' "$STATE_DIR/journal.log"
}

@test "a new port syncs immediately even while a failed sync backs off" {
  write_renewal_loop_stubs
  run env ITERATIONS=5 SYNC_FAILURES=1 PORT_CHANGE_AFTER=2 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -eq 2 ]
}

@test "sync retry backoff doubles per consecutive failure up to its maximum" {
  write_renewal_loop_stubs
  stub_systemd_cat '$STATE_DIR/journal.log'
  # Real one-second renewals so the loop's SECONDS clock can reach each retry.
  cat > "$TMPBIN/sleep" <<'EOF'
#!/usr/bin/env bash
n="$(( $(cat "$STATE_DIR/iterations" 2>/dev/null || echo 0) + 1 ))"
printf '%s\n' "$n" > "$STATE_DIR/iterations"
command -p sleep 1.05
if (( n >= ITERATIONS )); then exit 42; fi
EOF
  run env ITERATIONS=9 SYNC_FAILURES=99 QBT_SYNC_RETRY_BACKOFF_SECONDS=1 QBT_SYNC_RETRY_BACKOFF_MAX_SECONDS=2 \
    bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  grep -F '(1 consecutive); retrying port 45678 in 1s' "$STATE_DIR/journal.log"
  grep -F '(2 consecutive); retrying port 45678 in 2s' "$STATE_DIR/journal.log"
  grep -F '(3 consecutive); retrying port 45678 in 2s' "$STATE_DIR/journal.log"
  run grep -E 'retrying port 45678 in ([3-9]|[1-9][0-9]+)s' "$STATE_DIR/journal.log"
  [ "$status" -eq 1 ]
}

@test "unchanged renewals still re-run the sync after the drift interval" {
  write_renewal_loop_stubs
  run env ITERATIONS=6 QBT_SYNC_DRIFT_INTERVAL_SECONDS=0 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/sync-count")" -ge 2 ]
}

@test "a dropped mark-capable call is retried on the next renewal" {
  write_renewal_loop_stubs
  cat > "$SERVER_MANAGER_SCRIPT" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SERVER_MANAGER_LOG"
[[ "$(grep -c mark-capable "$SERVER_MANAGER_LOG")" -gt 1 ]]
EOF
  run env ITERATIONS=5 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-capable wg-good 45678$' "$SERVER_MANAGER_LOG")" -eq 2 ]
}

@test "allocator queues startup and requires a fresh lease from an active producer" {
  cat > "$TMPBIN/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STATE_DIR/systemctl.log"
case "$1" in
  --no-block) exit "${START_RESULT:-0}" ;;
  is-active) exit "${ACTIVE_RESULT:-0}" ;;
  *) exit 0 ;;
esac
EOF
  stub_command journalctl 'exit 0'
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
touch "$STATE_DIR/synced"
EOF
  chmod +x "$TMPBIN/systemctl" "$TMPBIN/journalctl"
  export WAIT_TRIES=2 WAIT_INTERVAL_SECONDS=0
  run bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 1 ]
  [ ! -f "$STATE_DIR/synced" ]
  cat > "$STATE_FILE" <<EOF
CURRENT_PORT=45678
CURRENT_IP=10.2.0.2
LEASE_EXPIRES_AT=1
LEASE_BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
LEASE_GENERATION=fixture-generation
EOF
  run bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 1 ]
  [ ! -f "$STATE_DIR/synced" ]
  sed -i "s/^LEASE_EXPIRES_AT=.*/LEASE_EXPIRES_AT=$(( $(date +%s) + 60 ))/" "$STATE_FILE"
  run env ACTIVE_RESULT=1 bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 1 ]
  [ ! -f "$STATE_DIR/synced" ]
  run env START_RESULT=1 bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 1 ]
  [[ "$output" == *"not canceled"* ]]
  [ ! -f "$STATE_DIR/synced" ]
  run bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 0 ]
  [ -f "$STATE_DIR/synced" ]
  grep -Fx -- '--no-block start proton-port-forward@sonarr.service' "$STATE_DIR/systemctl.log"
}

@test "allocator enforces its overall deadline even when the systemctl client stalls" {
  rm "$TMPBIN/timeout"
  mkfifo "$STATE_DIR/blocked"
  cat > "$TMPBIN/systemctl" <<'EOF'
#!/usr/bin/env bash
exec 7<>"$STATE_DIR/blocked"
read -r -t 10 -u 7 ignored
EOF
  chmod +x "$TMPBIN/systemctl"
  before="$SECONDS"
  run env ALLOCATION_TIMEOUT_SECONDS=1 bash ./proton-qbt-allocate-and-sync.sh sonarr
  [ "$status" -eq 1 ]
  [[ "$output" == *"not canceled"* ]]
  [ "$((SECONDS - before))" -lt 5 ]
}

@test "elapsed replies and failed atomic rename never publish partial lease state" {
  export REAL_DATE
  REAL_DATE="$(command -v date)"
  cat > "$TMPBIN/date" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == +%s ]]; then cat "$STATE_DIR/clock"; else exec "$REAL_DATE" "$@"; fi
EOF
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
if [[ "$4" == tcp && "${EXPIRE_DURING_REQUEST:-0}" == 1 ]]; then
  printf '170\n' > "$STATE_DIR/clock"
fi
printf 'Mapped public port 45678 protocol %s lifetime 60\n' "$4"
EOF
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
touch "$STATE_DIR/synced"
EOF
  chmod +x "$TMPBIN/date"
  printf '100\n' > "$STATE_DIR/clock"
  printf 'previous-state\n' > "$STATE_FILE"
  run env EXPIRE_DURING_REQUEST=1 bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 1 ]
  [ "$(cat "$STATE_FILE")" = previous-state ]
  [ ! -f "$STATE_DIR/synced" ]
  cat > "$TMPBIN/mv" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$TMPBIN/mv"
  printf '100\n' > "$STATE_DIR/clock"
  run bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 1 ]
  [ "$(cat "$STATE_FILE")" = previous-state ]
  [ ! -f "$STATE_DIR/synced" ]
  run compgen -G "$STATE_FILE.*"
  [ "$status" -eq 1 ]
}

# Exit-IP DNSBL screen fixtures. $STATE_DIR/exits maps each selected profile to
# the public address and port its NAT-PMP replies report; $STATE_DIR/listed
# holds the DNSBL query names that answer as listed (127.0.0.9).
write_dnsbl_stubs() {
  write_renewal_loop_stubs
  stub_systemd_cat '$STATE_DIR/journal.log'
  # Each renewal ends in sleep: wait until the loop has no other child (a
  # background sync it started), so screening never races a running sync.
  cat > "$TMPBIN/sleep" <<'EOF'
#!/usr/bin/env bash
command -p -v pgrep >/dev/null || { echo 'sleep stub: pgrep (procps) is required' >&2; exit 99; }
n="$(( $(cat "$STATE_DIR/iterations" 2>/dev/null || echo 0) + 1 ))"
printf '%s\n' "$n" > "$STATE_DIR/iterations"
for _ in $(seq 200); do
  [[ -z "$(command -p pgrep -P "$PPID" | grep -vx "$$")" ]] && break
  command -p sleep 0.05
done
if (( n >= ITERATIONS )); then exit 42; fi
EOF
  chmod +x "$TMPBIN/sleep"
  cat > "$TMPBIN/natpmpc" <<'EOF'
#!/usr/bin/env bash
profile="$(awk -F= '$1 == "SELECTED_WG_PROFILE" {print $2}' "$SERVER_SELECTION_FILE")"
read -r _ ip port < <(grep "^$profile " "$STATE_DIR/exits")
printf 'initnatpmp() returned 0 (SUCCESS)\nusing gateway : 10.2.0.1\nsendpublicaddressrequest returned 2 (SUCCESS)\n'
printf '%s\n' "${PUBLIC_LINE-Public IP address : $ip}"
printf 'epoch = 1\nsendnewportmappingrequest returned 12 (SUCCESS)\n'
printf 'Mapped public port %s protocol %s to local port 1 lifetime 60\n' "$port" "$4"
EOF
  cat > "$TMPBIN/ip" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-4" && "$2" == "addr" && "$3" == "show" ]]; then
  printf '3: %s\n    inet 10.2.0.2/32 scope global %s\n' "$4" "$4"
  exit 0
fi
if [[ "$1" == "-4" && "$2" == "route" && "$3" == "get" ]]; then
  printf '%s\n' "$*" >> "$STATE_DIR/route.log"
  printf '%s from %s dev %s uid 0 \n    cache \n' "$4" "$6" "${ROUTE_DEV:-proton}"
  exit 0
fi
exit 1
EOF
  cat > "$TMPBIN/timeout" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STATE_DIR/timeout.log"
while [[ "$1" == --* ]]; do shift; done
shift
exec "$@"
EOF
  stub_command dig <<'EOF'
printf '%s\n' "$*" >> "$STATE_DIR/dig.log"
qname="${@: -2:1}"
if [[ -n "${CLOCK_STEP:-}" && ! -f "$STATE_DIR/clock-stepped" ]]; then
  printf '%s\n' "$(( $(cat "$STATE_DIR/clock") + CLOCK_STEP ))" > "$STATE_DIR/clock"
  touch "$STATE_DIR/clock-stepped"
fi
if [[ -n "${DIG_MOVE_SELECTION:-}" && ! -f "$STATE_DIR/selection-moved" ]]; then
  printf 'SELECTED_WG_PROFILE=%s\n' "$DIG_MOVE_SELECTION" > "$SERVER_SELECTION_FILE"
  touch "$STATE_DIR/selection-moved"
fi
case "${DIG_CASE:-}" in
  timeout)
    printf ';; communications error to 10.2.0.1#53: timed out\n;; no servers could be reached\n'
    exit 9
    ;;
  servfail)
    printf ';; Got answer:\n;; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n'
    exit 0
    ;;
  hijack | wildcard)
    answer=203.0.113.99
    if [[ "$DIG_CASE" == wildcard ]]; then answer=127.0.0.2; fi
    printf ';; Got answer:\n;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; ANSWER SECTION:\n'
    printf '%s 300 IN\tA\t%s\n' "$qname" "$answer"
    exit 0
    ;;
esac
calls="$(wc -l < "$STATE_DIR/dig.log")"
if grep -qxF "$qname" "$STATE_DIR/listed" 2>/dev/null && (( calls > ${LIST_AFTER:-0} )); then
  printf ';; Got answer:\n;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n'
  printf ';; OPT PSEUDOSECTION:\n; EDNS: version: 0, flags:; udp: 1232\n;; ANSWER SECTION:\n'
  printf '%s 300 IN\tA\t127.0.0.9\n' "$qname"
else
  printf ';; Got answer:\n;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n'
fi
EOF
  # wg-up call N moves to the Nth ROTATE_TO profile with a fresh generation and
  # no lease, as a reselection that changes server does. A missing entry or '-'
  # keeps the tunnel, as a reselection that returns the same server does.
  cat > "$WG_UP_SCRIPT" <<'EOF'
#!/usr/bin/env bash
printf '%s force=%s\n' "$*" "${PROTON_FORCE_RECONNECT:-}" >> "$STATE_DIR/wg-up.log"
n="$(wc -l < "$STATE_DIR/wg-up.log")"
read -r -a targets <<< "${ROTATE_TO:-}"
target="${targets[n - 1]:-}"
if [[ -n "$target" && "$target" != - ]]; then
  printf 'SELECTED_WG_PROFILE=%s\n' "$target" > "$SERVER_SELECTION_FILE"
  rm -f "${STATE_FILE:?}"
  printf 'generation-%s\n' "$n" > "$STATE_DIR/tunnel-generation"
fi
exit "${WG_UP_STATUS:-0}"
EOF
  cat > "$SERVER_MANAGER_SCRIPT" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SERVER_MANAGER_LOG"
[[ "$1" != mark-bad || -z "${MARK_BAD_FAILS:-}" ]]
EOF
  cat > "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
#!/usr/bin/env bash
port="$(awk -F= '$1 == "CURRENT_PORT" {print $2}' "$STATE_FILE" 2>/dev/null)"
printf '%s\n' "${port:-no-lease}" >> "$STATE_DIR/synced-ports"
printf 'sync\n' >> "$STATE_DIR/sync-count"
touch "$STATE_DIR/sync-done"
EOF
  chmod +x "$TMPBIN/natpmpc" "$TMPBIN/ip" "$TMPBIN/timeout" "$WG_UP_SCRIPT" "$SERVER_MANAGER_SCRIPT" "$QBITTORRENT_SYNC_SCRIPT"
  printf 'wg-good 198.51.100.171 45678\nwg-next 203.0.113.50 45679\n' > "$STATE_DIR/exits"
  printf '171.100.51.198.dnsbl.dronebl.org.\n' > "$STATE_DIR/listed"
}

reset_dnsbl_run() {
  local name
  for name in dig.log wg-up.log timeout.log route.log journal.log iterations sync-count sync-done synced-ports \
    exit-dnsbl-rotations.tsv selection-moved clock-stepped; do
    rm -f "${STATE_DIR:?}/$name"
  done
  rm -f "${SERVER_MANAGER_LOG:?}" "${STATE_FILE:?}"
  printf 'SELECTED_WG_PROFILE=wg-good\n' > "$SERVER_SELECTION_FILE"
  printf 'fixture-generation\n' > "$STATE_DIR/tunnel-generation"
}

@test "a listed fallback exit is cooled down, replaced without forcing, and only the new port is synced" {
  write_dnsbl_stubs
  run env ITERATIONS=4 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad ' "$SERVER_MANAGER_LOG")" -eq 1 ]
  grep -Fx 'mark-bad wg-good dnsbl-listed 86400' "$SERVER_MANAGER_LOG"
  grep -Fx 'mark-capable wg-good 45678' "$SERVER_MANAGER_LOG"
  grep -Fx 'mark-capable wg-next 45679' "$SERVER_MANAGER_LOG"
  [ "$(cat "$STATE_DIR/wg-up.log")" = 'sonarr force=0' ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45679 ]
  # The new tunnel gets a fresh request, not a refresh of the abandoned port.
  [ "$(grep -c -- 'natpmpc -a 1 0 udp 60' "$STATE_DIR/timeout.log")" -eq 2 ]
  grep -Fx -- '--kill-after=1s 3s dig -r -4 -b 10.2.0.2 @10.2.0.1 +timeout=1 +tries=2 +ignore +noall +comments +answer 171.100.51.198.dnsbl.dronebl.org. A' "$STATE_DIR/timeout.log"
  grep -Fx -- "--kill-after=2s 5s $SERVER_MANAGER_SCRIPT mark-bad wg-good dnsbl-listed 86400" "$STATE_DIR/timeout.log"
  grep -Fx -- '--kill-after=5s 120s '"$WG_UP_SCRIPT"' sonarr' "$STATE_DIR/timeout.log"
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 3 ]
  [ "$(sed -n 2p "$STATE_DIR/dig.log")" = '-r -4 -b 10.2.0.2 @10.2.0.1 +timeout=1 +tries=2 +ignore +noall +comments +answer 1.0.0.127.dnsbl.dronebl.org. A' ]
  grep -F '50.113.0.203.dnsbl.dronebl.org. A' "$STATE_DIR/dig.log"
  [ "$(cut -f2 "$STATE_DIR/exit-dnsbl-rotations.tsv")" = wg-good ]
  [ "$(stat -c %a "$STATE_DIR/exit-dnsbl-rotations.tsv")" = 600 ]
  grep -F 'WARNING: Exit DNSBL [sonarr]: exit 198.51.100.171 of wg-good is listed in dnsbl.dronebl.org (127.0.0.9)' "$STATE_DIR/journal.log"
  grep -F 'Exit DNSBL [sonarr]: left listed exit 198.51.100.171 of wg-good; now on wg-next, requesting a new port' "$STATE_DIR/journal.log"
  grep -F 'Exit DNSBL [sonarr]: exit 203.0.113.50 of wg-next is not listed in dnsbl.dronebl.org' "$STATE_DIR/journal.log"
}

@test "a clean fallback exit is looked up once per recheck interval and synced normally" {
  write_dnsbl_stubs
  : > "$STATE_DIR/listed"
  run env ITERATIONS=4 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 1 ]
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -F 'Exit DNSBL [sonarr]: active; dnsbl.dronebl.org via 10.2.0.1 on proton, recheck 3600s' "$STATE_DIR/journal.log"
  grep -F 'exit 198.51.100.171 of wg-good is not listed in dnsbl.dronebl.org; next check in 3600s' "$STATE_DIR/journal.log"
  reset_dnsbl_run
  run env ITERATIONS=4 EXIT_DNSBL_RECHECK_SECONDS=0 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 4 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "lookup failures, unexpected answers, and a resolver that answers everything fail open" {
  write_dnsbl_stubs
  for dig_case in timeout servfail hijack wildcard; do
    reset_dnsbl_run
    run env ITERATIONS=4 DIG_CASE="$dig_case" ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    run grep -F mark-bad "$SERVER_MANAGER_LOG"
    [ "$status" -ne 0 ]
    [ ! -f "$STATE_DIR/wg-up.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
    [ "$(grep -c 'lookup of exit 198.51.100.171 of wg-good failed' "$STATE_DIR/journal.log")" -eq 1 ]
    grep -F 'failing open, retrying in 300s' "$STATE_DIR/journal.log"
  done
  grep -F 'failed (the resolver failed the RFC 5782 control query (127.0.0.2))' "$STATE_DIR/journal.log"
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 2 ]
  reset_dnsbl_run
  run env ITERATIONS=4 DIG_CASE=timeout EXIT_DNSBL_RETRY_SECONDS=0 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 4 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
}

@test "a resolver that is not routed through the instance tunnel is never queried" {
  write_dnsbl_stubs
  run env ITERATIONS=3 ROUTE_DEV=enp86s0 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ ! -f "$STATE_DIR/dig.log" ]
  grep -Fx -- '-4 route get 10.2.0.1 from 10.2.0.2' "$STATE_DIR/route.log"
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -F 'failed (resolver 10.2.0.1 is not routed through proton from 10.2.0.2; not queried)' "$STATE_DIR/journal.log"
}

@test "a missing dig disables the screen once without stopping port forwarding" {
  write_dnsbl_stubs
  rm -f "${TMPBIN:?}/dig"
  for cmd in bash awk cat chmod date dirname grep mkdir mktemp mv rm seq touch wc; do
    ln -s "$(command -v "$cmd")" "$TMPBIN/$cmd"
  done
  run env PATH="$TMPBIN" ITERATIONS=3 ROTATE_TO=wg-next "$BASH" ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c 'dig is not installed (Debian/Ubuntu package bind9-dnsutils); check disabled' "$STATE_DIR/journal.log")" -eq 1 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "only the Docker fallback owner screens its exit by default" {
  write_dnsbl_stubs
  for setting in DOCKER_FALLBACK_INSTANCE=radarr DOCKER_FALLBACK_VPN_ROUTING=off EXIT_DNSBL_CHECK=off; do
    reset_dnsbl_run
    run env ITERATIONS=3 ROTATE_TO=wg-next "$setting" bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    [ ! -f "$STATE_DIR/dig.log" ]
    [ ! -f "$STATE_DIR/wg-up.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
    grep -E 'Exit DNSBL \[sonarr\]: (inactive|disabled)' "$STATE_DIR/journal.log"
  done
  reset_dnsbl_run
  run env -u DOCKER_FALLBACK_INSTANCE -u DOCKER_FALLBACK_VPN_ROUTING -u EXIT_DNSBL_CHECK \
    ITERATIONS=4 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  grep -Fx 'mark-bad wg-good dnsbl-listed 86400' "$SERVER_MANAGER_LOG"
  [ "$(cat "$STATE_DIR/synced-ports")" = 45679 ]
}

@test "log mode, a zero rotation budget, and a pool-less tunnel only report a listed exit" {
  write_dnsbl_stubs
  for setting in EXIT_DNSBL_CHECK=log EXIT_DNSBL_MAX_ROTATIONS=0 SERVER_POOL_ENABLED=off; do
    reset_dnsbl_run
    run env ITERATIONS=3 ROTATE_TO=wg-next "$setting" bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 2 ]
    grep -F 'keeping listed exit 198.51.100.171' "$STATE_DIR/journal.log"
    run grep -F mark-bad "$SERVER_MANAGER_LOG"
    [ "$status" -ne 0 ]
    [ ! -f "$STATE_DIR/wg-up.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  done
}

@test "a reselection without an alternative keeps the listed exit, tunnel, and port" {
  write_dnsbl_stubs
  run env ITERATIONS=4 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 1 ]
  [ "$(cat "$STATE_DIR/wg-up.log")" = 'sonarr force=0' ]
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 2 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -Fx 'LEASE_GENERATION=fixture-generation' "$STATE_FILE"
  [ "$(wc -l < "$STATE_DIR/exit-dnsbl-rotations.tsv")" -eq 1 ]
  grep -F 'keeping listed exit 198.51.100.171 on wg-good because the selector has no other server available; next check in 3600s' "$STATE_DIR/journal.log"
}

@test "a reselection that returns to the listed exit it left is kept without another rotation" {
  write_dnsbl_stubs
  run env ITERATIONS=4 ROTATE_TO=wg-good bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad ' "$SERVER_MANAGER_LOG")" -eq 1 ]
  [ "$(wc -l < "$STATE_DIR/wg-up.log")" -eq 1 ]
  [ "$(wc -l < "$STATE_DIR/dig.log")" -eq 2 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -F 'keeping listed exit 198.51.100.171 on wg-good because the reselection returned to it' "$STATE_DIR/journal.log"
}

@test "the persisted rotation budget bounds reselections across loop restarts" {
  write_dnsbl_stubs
  now="$(date +%s)"
  printf '%s\twg-a\n%s\twg-b\n%s\twg-c\n' "$now" "$now" "$now" > "$STATE_DIR/exit-dnsbl-rotations.tsv"
  run env ITERATIONS=3 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -F 'because the rotation budget is spent (3 in 86400s)' "$STATE_DIR/journal.log"
  reset_dnsbl_run
  printf '%s\twg-a\n%s\twg-b\n%s\twg-c\n' "$((now - 90000))" "$((now - 90000))" "$now" > "$STATE_DIR/exit-dnsbl-rotations.tsv"
  run env ITERATIONS=3 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  grep -Fx 'mark-bad wg-good dnsbl-listed 86400' "$SERVER_MANAGER_LOG"
  [ "$(cut -f2 "$STATE_DIR/exit-dnsbl-rotations.tsv" | tr '\n' ' ')" = 'wg-c wg-good ' ]
}

@test "successive listed exits rotate until the budget is spent and only the kept last exit is synced" {
  write_dnsbl_stubs
  printf 'wg-good 198.51.100.171 45678\nwg-b 198.51.100.172 45679\nwg-c 198.51.100.173 45680\nwg-d 198.51.100.174 45681\n' > "$STATE_DIR/exits"
  printf '%s.100.51.198.dnsbl.dronebl.org.\n' 171 172 173 174 > "$STATE_DIR/listed"
  run env ITERATIONS=6 ROTATE_TO='wg-b wg-c wg-d' bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad ' "$SERVER_MANAGER_LOG")" -eq 3 ]
  [ "$(wc -l < "$STATE_DIR/wg-up.log")" -eq 3 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45681 ]
  grep -F 'keeping listed exit 198.51.100.174 on wg-d because the rotation budget is spent (3 in 86400s)' "$STATE_DIR/journal.log"
}

@test "a busy recovery or sync lock defers the rotation and holds the listed port's sync twice" {
  write_dnsbl_stubs
  rm -f "${TMPBIN:?}/flock"
  for lock in "$RECOVERY_LOCK_FILE" "$STATE_DIR/qbt-sync.lock"; do
    reset_dnsbl_run
    exec {lock_fd}>"$lock"
    flock "$lock_fd"
    run env ITERATIONS=4 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
    flock -u "$lock_fd"
    exec {lock_fd}>&-
    [ "$status" -eq 42 ]
    run grep -F mark-bad "$SERVER_MANAGER_LOG"
    [ "$status" -ne 0 ]
    [ ! -f "$STATE_DIR/wg-up.log" ]
    [ "$(grep -c 'rotation away from listed exit 198.51.100.171 deferred: ' "$STATE_DIR/journal.log")" -eq 1 ]
    grep -F 'holding the qBittorrent sync of port 45678 while the rotation away from listed exit 198.51.100.171 is pending (2/2)' "$STATE_DIR/journal.log"
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  done
  grep -F 'deferred: a qBittorrent sync holds the sync lock' "$STATE_DIR/journal.log"
}

@test "a cooldown that cannot be recorded never reconnects" {
  write_dnsbl_stubs
  run env ITERATIONS=4 MARK_BAD_FAILS=1 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 4 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ ! -f "$STATE_DIR/exit-dnsbl-rotations.tsv" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  [ "$(grep -c 'deferred: the cooldown could not be recorded' "$STATE_DIR/journal.log")" -eq 1 ]
}

@test "a failed reselection keeps the loop renewing and never syncs a dropped lease" {
  write_dnsbl_stubs
  run env ITERATIONS=4 WG_UP_STATUS=1 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(cat "$STATE_DIR/iterations")" -eq 4 ]
  [ "$(cat "$STATE_DIR/wg-up.log")" = 'sonarr force=0' ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  grep -F 'ERROR: Exit DNSBL [sonarr]: reselection away from listed exit 198.51.100.171 failed; renewal continues on the current tunnel' "$STATE_DIR/journal.log"
  grep -F 'because the reselection failed; next check in 300s' "$STATE_DIR/journal.log"
  reset_dnsbl_run
  run env ITERATIONS=4 WG_UP_STATUS=1 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45679 ]
  grep -F 'failed after the tunnel changed; the next renewal recovers the tunnel' "$STATE_DIR/journal.log"
}

@test "a recheck that finds a newly listed exit rotates once" {
  write_dnsbl_stubs
  run env ITERATIONS=4 EXIT_DNSBL_RECHECK_SECONDS=0 LIST_AFTER=1 ROTATE_TO=wg-next \
    bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 1 ]
  [ "$(wc -l < "$STATE_DIR/wg-up.log")" -eq 1 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = $'45678\n45679' ]
}

@test "too little lease slack defers the rotation to the next renewal" {
  write_dnsbl_stubs
  export REAL_DATE
  REAL_DATE="$(command -v date)"
  cat > "$TMPBIN/date" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == +%s ]]; then cat "$STATE_DIR/clock"; else exec "$REAL_DATE" "$@"; fi
EOF
  chmod +x "$TMPBIN/date"
  printf '1000\n' > "$STATE_DIR/clock"
  run env ITERATIONS=4 NATPMP_TIMEOUT_SECONDS=15 CLOCK_STEP=5 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c 'deferred: too little lease slack before the next renewal' "$STATE_DIR/journal.log")" -eq 1 ]
  grep -F 'is pending (1/2)' "$STATE_DIR/journal.log"
  run grep -F 'is pending (2/2)' "$STATE_DIR/journal.log"
  [ "$status" -ne 0 ]
  [ "$(grep -c '^mark-bad ' "$SERVER_MANAGER_LOG")" -eq 1 ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45679 ]
}

@test "only an anchored, public NAT-PMP address is screened" {
  write_dnsbl_stubs
  for line in '' 'readnatpmpresponseorretry() failed : invalid Public IP address 198.51.100.171' \
    'Public IP address : 999.1.1.1' 'Public IP address : 10.2.0.1' 'Public IP address : 127.0.0.2' \
    'Public IP address : 198.51.100.171.example' 'Public IP address: 198.51.100.171'; do
    reset_dnsbl_run
    run env ITERATIONS=3 ROTATE_TO=wg-next PUBLIC_LINE="$line" bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    [ ! -f "$STATE_DIR/dig.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
    [ "$(grep -c 'carried no usable public IPv4 address; not screening' "$STATE_DIR/journal.log")" -eq 1 ]
  done
}

@test "one-shot refreshes never screen the exit" {
  write_dnsbl_stubs
  run env ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr once
  [ "$status" -eq 0 ]
  [ ! -f "$STATE_DIR/dig.log" ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  run grep -F 'Exit DNSBL' "$STATE_DIR/journal.log"
  [ "$status" -ne 0 ]
}

@test "invalid screen settings disable the screen without stopping port forwarding" {
  write_dnsbl_stubs
  for setting in EXIT_DNSBL_CHECK=on EXIT_DNSBL_COOLDOWN_SECONDS=6h EXIT_DNSBL_COOLDOWN_SECONDS=0 \
    EXIT_DNSBL_RETRY_SECONDS=08 EXIT_DNSBL_MAX_ROTATIONS=-1 EXIT_DNSBL_ROTATION_WINDOW_SECONDS=1000000 \
    'EXIT_DNSBL_ZONE=bad zone'; do
    reset_dnsbl_run
    run env ITERATIONS=3 ROTATE_TO=wg-next "$setting" bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    grep -E 'ERROR: Exit DNSBL \[sonarr\]: .*; check disabled' "$STATE_DIR/journal.log"
    [ ! -f "$STATE_DIR/dig.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  done
}

@test "a selection change during screening is never cooled down" {
  write_dnsbl_stubs
  printf 'wg-good 198.51.100.171 45678\nwg-other 203.0.113.60 45680\n' > "$STATE_DIR/exits"
  run env ITERATIONS=3 DIG_MOVE_SELECTION=wg-other ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  grep -F 'the tunnel or selection changed before rotating away from 198.51.100.171; re-screening on the next renewal' "$STATE_DIR/journal.log"
}

@test "a kept listed exit is looked up again at its recheck and replaced once a server is free" {
  write_dnsbl_stubs
  # The first reselection finds no other server; the second, at the recheck, moves.
  run env ITERATIONS=5 EXIT_DNSBL_RECHECK_SECONDS=0 ROTATE_TO='- wg-next' bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 2 ]
  [ "$(wc -l < "$STATE_DIR/wg-up.log")" -eq 2 ]
  [ "$(wc -l < "$STATE_DIR/exit-dnsbl-rotations.tsv")" -eq 2 ]
  grep -F 'keeping listed exit 198.51.100.171 on wg-good because the selector has no other server available; next check in 0s' "$STATE_DIR/journal.log"
  grep -F 'left listed exit 198.51.100.171 of wg-good; now on wg-next, requesting a new port' "$STATE_DIR/journal.log"
  [ "$(cat "$STATE_DIR/synced-ports")" = $'45678\n45679' ]
}

@test "the recovery and sync locks stay held while the reselection runs" {
  write_dnsbl_stubs
  rm -f "${TMPBIN:?}/flock"
  cat > "$WG_UP_SCRIPT" <<'EOF'
#!/usr/bin/env bash
for lock in "$RECOVERY_LOCK_FILE" "$STATE_DIR/qbt-sync.lock"; do
  if flock -n "$lock" true; then printf 'free '; else printf 'held '; fi
done >> "$STATE_DIR/lock-probe"
printf '%s force=%s\n' "$*" "${PROTON_FORCE_RECONNECT:-}" >> "$STATE_DIR/wg-up.log"
EOF
  chmod +x "$WG_UP_SCRIPT"
  # The kept rotation is followed by that renewal's sync, which probes from
  # inside the still-running loop that the rotation released both locks.
  cat >> "$QBITTORRENT_SYNC_SCRIPT" <<'EOF'
for lock in "$RECOVERY_LOCK_FILE" "$STATE_DIR/qbt-sync.lock"; do
  if flock -n "$lock" true; then printf 'free '; else printf 'held '; fi
done >> "$STATE_DIR/release-probe"
EOF
  run env ITERATIONS=3 bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(cat "$STATE_DIR/wg-up.log")" = 'sonarr force=0' ]
  [ "$(cat "$STATE_DIR/lock-probe")" = 'held held ' ]
  [ "$(cat "$STATE_DIR/release-probe")" = 'free free ' ]
}

@test "a rotation that cannot be recorded in the ledger never reconnects" {
  write_dnsbl_stubs
  export REAL_MKTEMP
  REAL_MKTEMP="$(command -v mktemp)"
  stub_command mktemp 'if [[ "$*" == *exit-dnsbl-rotations* ]]; then exit 1; fi; exec "$REAL_MKTEMP" "$@"'
  run env ITERATIONS=3 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 1 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ ! -e "$STATE_DIR/exit-dnsbl-rotations.tsv" ]
  grep -F 'ERROR: Exit DNSBL [sonarr]: could not record the rotation in' "$STATE_DIR/journal.log"
  grep -F 'because the rotation ledger is not writable; next check in 300s' "$STATE_DIR/journal.log"
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "an unreadable rotation ledger stops rotation before any cooldown" {
  write_dnsbl_stubs
  printf '%s\twg-a\n' "$(date +%s)" > "$STATE_DIR/exit-dnsbl-rotations.tsv"
  export REAL_AWK
  REAL_AWK="$(command -v awk)"
  stub_command awk 'if [[ "$*" == *exit-dnsbl-rotations.tsv* ]]; then exit 2; fi; exec "$REAL_AWK" "$@"'
  run env ITERATIONS=3 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  grep -F 'ERROR: Exit DNSBL [sonarr]: cannot read' "$STATE_DIR/journal.log"
  grep -F 'because the rotation ledger is unreadable' "$STATE_DIR/journal.log"
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "a rotation that stays deferred past its retry window keeps the exit until the next lookup" {
  write_dnsbl_stubs
  run env ITERATIONS=4 MARK_BAD_FAILS=1 EXIT_DNSBL_RETRY_SECONDS=0 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  grep -F 'keeping listed exit 198.51.100.171 on wg-good because the rotation stayed deferred; next check in 0s' "$STATE_DIR/journal.log"
  # The expired deferral is kept, then the next lookup starts a fresh window.
  [ "$(grep -c '^mark-bad wg-good dnsbl-listed 86400$' "$SERVER_MANAGER_LOG")" -eq 2 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "lease timings without rotation slack make the screen report a listed exit only" {
  write_dnsbl_stubs
  run env ITERATIONS=3 NATPMP_TIMEOUT_SECONDS=16 ROTATE_TO=wg-next bash ./proton-port-forward-safe.sh sonarr loop
  [ "$status" -eq 42 ]
  grep -F 'WARNING: Exit DNSBL [sonarr]: PORT_LEASE_SECONDS=60 leaves 9s beyond the NAT-PMP renewal budget, but a rotation needs 10s; reporting listed exits only' "$STATE_DIR/journal.log"
  grep -F 'report only (the lease timing leaves too little slack)' "$STATE_DIR/journal.log"
  grep -F 'keeping listed exit 198.51.100.171 on wg-good because rotation is off (the lease timing leaves too little slack)' "$STATE_DIR/journal.log"
  run grep -F mark-bad "$SERVER_MANAGER_LOG"
  [ "$status" -ne 0 ]
  [ ! -f "$STATE_DIR/wg-up.log" ]
  [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
}

@test "non-ASCII digits in screen settings disable the screen without stopping port forwarding" {
  # Use a locale in which regex ranges such as [0-9] match non-ASCII digits,
  # the condition the explicit ASCII classes guard against.
  DNSBL_TEST_LOCALE=""
  for loc in en_US.UTF-8 C.UTF-8; do
    if LC_ALL="$loc" bash -c '[[ ３ =~ ^[0-9]$ ]]' 2>/dev/null; then
      DNSBL_TEST_LOCALE="$loc"
      break
    fi
  done
  [[ -n "$DNSBL_TEST_LOCALE" ]] || skip 'no installed locale lets regex ranges match non-ASCII digits'
  write_dnsbl_stubs
  for setting in EXIT_DNSBL_RECHECK_SECONDS=３６００ EXIT_DNSBL_MAX_ROTATIONS=３ EXIT_DNSBL_COOLDOWN_SECONDS=８６４００ \
    EXIT_DNSBL_ZONE=dnsbl.dronebl.örg; do
    reset_dnsbl_run
    run env LC_ALL="$DNSBL_TEST_LOCALE" ITERATIONS=3 ROTATE_TO=wg-next "$setting" bash ./proton-port-forward-safe.sh sonarr loop
    [ "$status" -eq 42 ]
    grep -E 'ERROR: Exit DNSBL \[sonarr\]: .*; check disabled' "$STATE_DIR/journal.log"
    [ ! -f "$STATE_DIR/dig.log" ]
    [ "$(cat "$STATE_DIR/synced-ports")" = 45678 ]
  done
}
