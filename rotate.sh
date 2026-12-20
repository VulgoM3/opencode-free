#!/usr/bin/env bash
# Cloudflare WARP egress rotator for OpenCode free models.
# Userspace only: no root, no system-wide network changes.

set -uo pipefail

ROOT="${OPENCODE_FREE_HOME:-$HOME/.local/share/opencode-free}"
USQUE="$ROOT/bin/usque"
CFG="$ROOT/warp/config.json"
CFG_NEW="$ROOT/warp/config.json.new"
CFG_BAK="$ROOT/warp/config.json.bak"
PIDFILE="$ROOT/run/usque.pid"
MARKER="$ROOT/run/manual-stop"
LOGFILE="$ROOT/logs/usque.log"
ROTLOG="$ROOT/logs/rotate.log"
PROXY_HOST="127.0.0.1"
PROXY_PORT="${OPENCODE_FREE_PORT:-18080}"
PROXY_URL="http://$PROXY_HOST:$PROXY_PORT"
LOCK_WAIT=30

MODE="rotate"
QUIET=0
for arg in "$@"; do
  case "$arg" in
    --quiet) QUIET=1 ;;
    ensure|rotate|stop) MODE="$arg" ;;
  esac
done

mkdir -p "$ROOT/warp" "$ROOT/run" "$ROOT/logs"

say() { [ "$QUIET" = 1 ] || echo "[opencode-free] $*"; }
log() { echo "$(date -Is) $*" >> "$ROTLOG"; }

exec 9>"$ROOT/run/rotate.lock"
flock -w "$LOCK_WAIT" 9 || { log "rotate: lock timeout"; exit 1; }

# usque and curl must never inherit the HTTP(S)_PROXY exported by the wrapper:
# usque talks to Cloudflare directly, and curl already uses -x explicitly.
# (Without this, registration during a rotation tries to go through the proxy
# that was just stopped -> connection refused -> rotation always fails.)
no_proxy_env() {
  env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u NO_PROXY \
      -u http_proxy -u https_proxy -u all_proxy -u no_proxy "$@"
}

usque_pid() {
  [ -f "$PIDFILE" ] && cat "$PIDFILE" 2>/dev/null || true
}

# True only if <pid> is really our usque proxy (guards against stale pidfiles
# and PID reuse killing an unrelated process).
pid_is_our_usque() {
  local pid="$1" args
  [ -n "$pid" ] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  args="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  [[ "$args" == "$USQUE "*"l4-http-proxy"*" -p $PROXY_PORT "* ]]
}

list_our_usque_pids() {
  local p
  for p in $(pgrep -f "l4-http-proxy" 2>/dev/null || true); do
    pid_is_our_usque "$p" && printf '%s\n' "$p"
  done
}

stop_usque() {
  local pid p
  local pids=()
  pid="$(usque_pid)"
  if pid_is_our_usque "$pid"; then
    pids+=("$pid")
  fi
  while IFS= read -r p; do
    [ -n "$p" ] && pids+=("$p")
  done < <(list_our_usque_pids)
  for p in "${pids[@]}"; do
    kill "$p" 2>/dev/null || true
  done
  for p in "${pids[@]}"; do
    for _ in $(seq 1 30); do
      kill -0 "$p" 2>/dev/null || break
      sleep 0.1
    done
    kill -9 "$p" 2>/dev/null || true
  done
  rm -f "$PIDFILE"
}

is_ip_like() {
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && return 0
  [[ "$1" == *:* && "$1" =~ ^[0-9a-fA-F:]+$ ]] && return 0
  return 1
}

ip_via_proxy() {
  local out
  out="$(no_proxy_env curl -s --connect-timeout 2 --max-time 6 -x "$PROXY_URL" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)"
  out="$(printf '%s\n' "$out" | awk -F= '$1=="ip"{print $2; exit}')"
  if ! is_ip_like "$out"; then
    out="$(no_proxy_env curl -s --connect-timeout 2 --max-time 6 -x "$PROXY_URL" https://api.ipify.org 2>/dev/null | tr -d '\r\n')"
  fi
  if is_ip_like "$out"; then
    printf '%s' "$out"
  else
    return 1
  fi
}

start_usque() {
  [ -f "$CFG" ] || return 1
  # keep the log from growing forever, without losing the previous run
  if [ -f "$LOGFILE" ] && [ "$(wc -c < "$LOGFILE" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$LOGFILE" "$LOGFILE.1" 2>/dev/null || true
  fi
  no_proxy_env nohup "$USQUE" -c "$CFG" l4-http-proxy -b "$PROXY_HOST" -p "$PROXY_PORT" \
    </dev/null >>"$LOGFILE" 2>&1 9>&- &
  local pid=$!
  echo "$pid" > "$PIDFILE"
  local ip deadline=$((SECONDS + 15))
  while [ "$SECONDS" -lt "$deadline" ]; do
    ip="$(ip_via_proxy || true)"
    if [ -n "$ip" ]; then
      printf '%s' "$ip"
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    sleep 0.5
  done
  stop_usque
  return 1
}

# Register into a temp config so the current working config is never destroyed
# by a failed attempt.
register_new() {
  rm -f "$CFG_NEW"
  if no_proxy_env timeout 20 "$USQUE" -c "$CFG_NEW" register --accept-tos >> "$ROOT/logs/register.log" 2>&1 \
     && [ -f "$CFG_NEW" ]; then
    chmod 600 "$CFG_NEW"
    return 0
  fi
  rm -f "$CFG_NEW"
  return 1
}

if [ "$MODE" = "stop" ]; then
  # marker tells the plugin's auto-recovery not to revive the proxy while an
  # opencode-free session is still open
  touch "$MARKER"
  stop_usque
  log "proxy stopped"
  say "proxy parado"
  exit 0
fi

if [ "$MODE" = "ensure" ]; then
  [ -f "$MARKER" ] && exit 1
  current="$(ip_via_proxy || true)"
  if [ -n "$current" ]; then
    [ "$QUIET" = 1 ] || printf '%s\n' "$current"
    exit 0
  fi
  stop_usque
  if ip="$(start_usque)"; then
    log "ensure: proxy restarted (ip $ip)"
    [ "$QUIET" = 1 ] || printf '%s\n' "$ip"
    exit 0
  fi
  # no usable config: fall through to a full rotation
  MODE="rotate"
fi

rm -f "$MARKER"
old_ip="$(ip_via_proxy || true)"
# NOTE: the old proxy stays up while we register the new identity. If
# registration fails, the session keeps working on the current IP.
new_ip=""
for attempt in 1 2 3; do
  if ! register_new; then
    log "rotate attempt $attempt: registration failed"
    sleep $((attempt * 2))
    continue
  fi

  stop_usque
  rm -f "$CFG_BAK"
  if [ -f "$CFG" ]; then cp -p "$CFG" "$CFG_BAK"; fi
  mv -f "$CFG_NEW" "$CFG"

  if new_ip="$(start_usque)"; then
    if [ -n "$old_ip" ] && [ "$new_ip" = "$old_ip" ] && [ "$attempt" -lt 3 ]; then
      say "same WARP ip ($new_ip), re-registering"
      rm -f "$CFG_BAK"
      stop_usque
      sleep 1
      continue
    fi
    rm -f "$CFG_BAK"
    log "rotated ok: ${old_ip:-?} -> $new_ip (attempt $attempt)"
    say "ip: ${old_ip:-?} -> $new_ip"
    exit 0
  fi

  log "rotate attempt $attempt: proxy failed to start"
  stop_usque
  if [ -f "$CFG_BAK" ]; then
    mv -f "$CFG_BAK" "$CFG"
    if restored_ip="$(start_usque)"; then
      log "rotate attempt $attempt: restored previous config (ip $restored_ip)"
    fi
  fi
  sleep $((attempt * 2))
done

# Rotation failed: never leave the proxy dead if we still have a config.
if [ -z "$(ip_via_proxy || true)" ]; then
  stop_usque
  if [ -f "$CFG" ] && new_ip="$(start_usque)"; then
    log "rotation failed; proxy restored with existing ip $new_ip"
    say "rotation failed; proxy mantido no ip $new_ip"
    exit 1
  fi
fi

log "rotation failed"
say "rotation failed"
exit 1
