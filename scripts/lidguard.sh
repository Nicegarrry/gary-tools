#!/bin/bash
# Gary Tools background daemon — Sleep Guard + periodic git repo auto-pull.
#
# Settings & runtime files live in:
#   ~/Library/Application Support/Gary Tools/   (override via GARY_TOOLS_DATA_DIR)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DATA_DIR="${GARY_TOOLS_DATA_DIR:-$HOME/Library/Application Support/Gary Tools}"
mkdir -p "$DATA_DIR"

SETTINGS="$DATA_DIR/settings.conf"
if [ ! -f "$SETTINGS" ]; then
  if [ -f "$SCRIPT_DIR/settings.default.conf" ]; then
    cp "$SCRIPT_DIR/settings.default.conf" "$SETTINGS" 2>/dev/null || true
  elif [ -f "$SCRIPT_DIR/../config/settings.default.conf" ]; then
    cp "$SCRIPT_DIR/../config/settings.default.conf" "$SETTINGS" 2>/dev/null || true
  fi
fi

HERDR=""
JQ=$(command -v jq 2>/dev/null || echo /usr/bin/jq)
HELPER="$SCRIPT_DIR/lidguard-helper"
SYNC_SCRIPT="$SCRIPT_DIR/dev-pull-all.sh"
LABEL="com.$(whoami).garytools.daemon"
UID_NUM=$(id -u)

resolve_herdr() {
  local candidate
  for candidate in \
    "$(command -v herdr 2>/dev/null || true)" \
    "$HOME/.local/bin/herdr" \
    "/opt/homebrew/bin/herdr" \
    "/usr/local/bin/herdr"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      HERDR="$candidate"
      return 0
    fi
  done
  HERDR=""
  return 1
}

expand_dirs_list() {
  local input="$1" seg out=""
  while IFS= read -r seg; do
    seg=$(printf '%s' "$seg" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ -z "$seg" ] && continue
    seg="${seg/#\~/$HOME}"
    out="${out:+$out:}$seg"
  done < <(printf '%s\n' "$input" | tr ':' '\n')
  printf '%s' "$out"
}

has_existing_pull_dir() {
  local seg
  while IFS= read -r seg; do
    [ -n "$seg" ] && [ -d "$seg" ] && return 0
  done < <(printf '%s\n' "$AUTO_PULL_DIRS" | tr ':' '\n')
  return 1
}

# ── Settings ────────────────────────────────────────────────────────────────

load_settings() {
  ENABLED=no
  KEEP_AWAKE_ALWAYS=no
  KEEP_AWAKE_UNTIL=""
  MIN_BATTERY_PERCENT=20
  SLEEP_IN_LOW_POWER_MODE=yes
  HEAT_LIMIT=serious
  BATTERY_LID_CLOSED_LIMIT_HOURS=4
  WAIT_FOR_INPUT_MINUTES=3
  LOCK_SCREEN_WHEN_LID_CLOSES=yes
  LEAVE_ALONE_WITH_EXTERNAL_MONITOR=yes
  NOTIFY_ON_SLEEP=yes
  START_AT_LOGIN=yes
  TURN_ON_AT_LOGIN=no
  CHECK_EVERY_SECONDS=2
  WAIT_BEFORE_SLEEP_SECONDS=20
  AUTO_PULL_REPOS=yes
  AUTO_PULL_INTERVAL_MINUTES=60
  AUTO_PULL_DIR="$HOME/Developer"
  AUTO_PULL_DIRS=""

  if [ -f "$SETTINGS" ]; then
    local key raw value
    while IFS='=' read -r key raw; do
      key=$(echo "$key" | tr -d '[:space:]')
      raw=$(echo "$raw" | sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      value=$(echo "$raw" | tr '[:upper:]' '[:lower:]')
      case "$key" in
        ENABLED|KEEP_AWAKE_ALWAYS|SLEEP_IN_LOW_POWER_MODE|LEAVE_ALONE_WITH_EXTERNAL_MONITOR|\
        LOCK_SCREEN_WHEN_LID_CLOSES|NOTIFY_ON_SLEEP|START_AT_LOGIN|TURN_ON_AT_LOGIN|AUTO_PULL_REPOS)
          [[ "$value" =~ ^(yes|no)$ ]] && printf -v "$key" '%s' "$value" ;;
        MIN_BATTERY_PERCENT|CHECK_EVERY_SECONDS|WAIT_BEFORE_SLEEP_SECONDS|WAIT_FOR_INPUT_MINUTES|\
        AUTO_PULL_INTERVAL_MINUTES)
          [[ "$value" =~ ^[0-9]+$ ]] && printf -v "$key" '%s' "$value" ;;
        BATTERY_LID_CLOSED_LIMIT_HOURS)
          [[ "$value" =~ ^[0-9]+(\.[0-9]+)?$ ]] && printf -v "$key" '%s' "$value" ;;
        HEAT_LIMIT)
          [[ "$value" =~ ^(fair|serious|critical|off)$ ]] && HEAT_LIMIT=$value ;;
        KEEP_AWAKE_UNTIL)
          [[ "$raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}$ ]] && KEEP_AWAKE_UNTIL=$raw ;;
        AUTO_PULL_DIR)
          [ -n "$raw" ] && AUTO_PULL_DIR="${raw/#\~/$HOME}" ;;
        AUTO_PULL_DIRS)
          [ -n "$raw" ] && AUTO_PULL_DIRS=$(expand_dirs_list "$raw") ;;
      esac
    done < <(grep -E '^[[:space:]]*[A-Z_]+[[:space:]]*=' "$SETTINGS")
  fi

  [ -z "$AUTO_PULL_DIRS" ] && AUTO_PULL_DIRS="${AUTO_PULL_DIR:-$HOME/Developer}"
  [ "$CHECK_EVERY_SECONDS" -lt 1 ] && CHECK_EVERY_SECONDS=1
  [ "$AUTO_PULL_INTERVAL_MINUTES" -lt 5 ] && AUTO_PULL_INTERVAL_MINUTES=5
  LIMIT_SECONDS=$(awk "BEGIN {printf \"%d\", $BATTERY_LID_CLOSED_LIMIT_HOURS * 3600}")
  case "$HEAT_LIMIT" in fair) HEAT_LEVEL=1 ;; serious) HEAT_LEVEL=2 ;; critical) HEAT_LEVEL=3 ;; *) HEAT_LEVEL=99 ;; esac
}

set_setting() {
  if grep -qE "^$1=" "$SETTINGS" 2>/dev/null; then
    sed -i '' "s|^$1=.*|$1=$2|" "$SETTINGS"
  else
    echo "$1=$2" >> "$SETTINGS"
  fi
}

# ── Checks ──────────────────────────────────────────────────────────────────

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

herdr_counts() {
  if [ -z "$HERDR" ] || [ ! -x "$HERDR" ]; then
    echo "0 0"
    return
  fi
  local out
  out=$("$HERDR" agent list 2>/dev/null | "$JQ" -r '
    [.result.agents[]? | .agent_status] |
    "\(map(select(. == "working")) | length) \(map(select(. == "blocked")) | length)"' 2>/dev/null)
  echo "${out:-0 0}"
}

# Local T3 server only. A provider session can remain open between turns.
# Ignore stale runs from a previous server and never read prompts or replies.
t3_counts() {
  local dir="${T3CODE_HOME:-$HOME/.t3}/userdata" pid started counts
  [ -r "$dir/statev2.sqlite" ] && [ -r "$dir/server-runtime.json" ] || return 1
  read -r pid started <<< "$("$JQ" -r '[.pid, .startedAt] | @tsv' "$dir/server-runtime.json" 2>/dev/null)"
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$started" =~ ^[0-9T:.+-]+Z$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  counts=$(/usr/bin/sqlite3 -init /dev/null -readonly -cmd '.timeout 150' -separator ' ' "$dir/statev2.sqlite" "
    WITH active AS (
      SELECT DISTINCT r.thread_id, EXISTS (
        SELECT 1 FROM orchestration_v2_projection_runtime_requests q
        WHERE q.thread_id = r.thread_id AND q.resolved_at IS NULL
          AND q.status = 'pending' AND q.created_at >= r.requested_at
      ) AS waiting
      FROM orchestration_v2_projection_runs r
      JOIN orchestration_v2_projection_threads t USING (thread_id)
      WHERE r.status = 'running' AND r.completed_at IS NULL
        AND julianday(r.requested_at) >= julianday('$started')
        AND t.deleted_at IS NULL AND t.archived_at IS NULL
    )
    SELECT count(*) FILTER (WHERE NOT waiting), count(*) FILTER (WHERE waiting) FROM active;
  " 2>/dev/null) || return 1
  [[ "$counts" =~ ^[0-9]+[[:space:]][0-9]+$ ]] || return 1
  echo "$counts"
}

agent_counts() {
  local hw hb tw tb counts
  resolve_herdr || true
  read -r hw hb <<< "$(herdr_counts)"
  counts=$(t3_counts) || counts=""
  read -r tw tb <<< "$counts"
  watcher_available=no
  if [ -n "$HERDR" ] || [ -n "$counts" ]; then watcher_available=yes; fi
  working=$((hw + tw))
  waiting=$((hb + tb))
  t3_working=${tw:-0}
}

# Diagnostic mode does not start the daemon or change power settings.
if [ "${1:-}" = --agent-counts ]; then
  agent_counts
  echo "$working $waiting $t3_working"
  exit 0
fi

lid_closed() { ioreg -r -k AppleClamshellState -d 4 | grep -q '"AppleClamshellState" = Yes'; }
on_power() { pmset -g batt | grep -q "AC Power"; }
battery_percent() { pmset -g batt | grep -Eo '[0-9]+%' | head -1 | tr -d %; }
low_power_mode() { pmset -g | grep -qE '^ *(powermode|lowpowermode) +1'; }
heat_level() { "$HELPER" thermal 2>/dev/null || echo 0; }

external_monitor() {
  local d total builtin
  d=$(system_profiler SPDisplaysDataType 2>/dev/null)
  total=$(echo "$d" | grep -c "Resolution:")
  builtin=$(echo "$d" | grep -c "Display Type: Built-in")
  [ "$total" -gt "$builtin" ]
}

login_marker() {
  local pid
  pid=$(ps -axo pid=,user=,comm= | awk -v u="$(whoami)" '$2==u && $3 ~ /loginwindow$/ {print $1; exit}')
  [ -n "$pid" ] && echo "$pid $(ps -o lstart= -p "$pid")"
}

pretty_duration() {
  local s=$1 h m
  [ "$s" -lt 0 ] && s=0
  h=$((s / 3600)); m=$(((s % 3600 + 59) / 60))
  [ "$m" -eq 60 ] && { h=$((h + 1)); m=0; }
  if [ "$h" -gt 0 ]; then echo "${h}h ${m}m"; else echo "${m}m"; fi
}

# ── Actions ─────────────────────────────────────────────────────────────────

sleep_block_is_on() { [ "$(pmset -g | awk '/SleepDisabled/ {print $2}')" = "1" ]; }
block_sleep() { sleep_block_is_on || { sudo -n /usr/bin/pmset -a disablesleep 1 && log "sleep blocked"; }; }
allow_sleep() { sleep_block_is_on && { sudo -n /usr/bin/pmset -a disablesleep 0 && log "sleep allowed"; }; }
write_status() { echo "$1|$2" > "$DATA_DIR/.status.tmp" && mv "$DATA_DIR/.status.tmp" "$DATA_DIR/.status"; }
lock_screen() { "$HELPER" lock && log "screen locked"; }

notify() {
  [ "$NOTIFY_ON_SLEEP" = yes ] || return
  osascript -e "display notification \"$1\" with title \"Gary Tools\"" >/dev/null 2>&1
}

force_sleep() {
  stop_caffeinate
  allow_sleep
  log "going to sleep: $1"
  echo "$(date '+%a %H:%M')|$1" > "$DATA_DIR/.last_sleep"
  notify "Mac went to sleep: $1"
  slept_with_lid_closed=yes
  holding_closed_lid=no
  sleep 1
  pmset sleepnow >/dev/null
}

start_caffeinate() {
  [ -n "$caff_pid" ] && kill -0 "$caff_pid" 2>/dev/null && return
  caffeinate -di -w $$ & caff_pid=$!
}
stop_caffeinate() { [ -n "$caff_pid" ] && kill "$caff_pid" 2>/dev/null; caff_pid=""; }

apply_start_at_login() {
  [ "$START_AT_LOGIN" = "$applied_start_at_login" ] && return
  local verb=enable; [ "$START_AT_LOGIN" = no ] && verb=disable
  launchctl "$verb" "gui/$UID_NUM/$LABEL" 2>/dev/null
  applied_start_at_login=$START_AT_LOGIN
  log "daemon start at login: $START_AT_LOGIN"
}

note_closed_lid() {
  [ "$lid" = closed ] && [ "$holding_closed_lid" = no ] || return 0
  if [ "$LEAVE_ALONE_WITH_EXTERNAL_MONITOR" = yes ] && external_monitor; then
    holding_closed_lid=monitor
  else
    holding_closed_lid=yes; log "lid closed — staying awake ($1)"
  fi
}

maybe_git_sync() {
  local trigger=no
  if [ -f "$DATA_DIR/.pull_now" ]; then
    rm -f "$DATA_DIR/.pull_now"
    trigger=yes
  elif [ "$AUTO_PULL_REPOS" = yes ]; then
    local interval=$((AUTO_PULL_INTERVAL_MINUTES * 60))
    if [ -z "$last_git_sync" ] || [ $((now - last_git_sync)) -ge "$interval" ]; then
      trigger=yes
    fi
  fi
  [ "$trigger" = yes ] || return 0
  [ -x "$SYNC_SCRIPT" ] || return 0
  has_existing_pull_dir || return 0
  if [ -n "$git_sync_pid" ] && kill -0 "$git_sync_pid" 2>/dev/null; then
    return 0
  fi
  last_git_sync=$now
  (
    summary=$("$SYNC_SCRIPT" --always --format log --dirs "$AUTO_PULL_DIRS" 2>/dev/null || echo "sync failed")
    [ -z "$summary" ] && summary="sync completed"
    echo "$(date +%s)|$(date '+%a %H:%M')|$summary" > "$DATA_DIR/.last_git_sync.tmp" && mv "$DATA_DIR/.last_git_sync.tmp" "$DATA_DIR/.last_git_sync"
    log "git sync: $summary"
  ) &
  git_sync_pid=$!
}

cleanup() { stop_caffeinate; allow_sleep; log "stopped"; exit 0; }
trap cleanup INT TERM

# ── Start-up ────────────────────────────────────────────────────────────────

holding_closed_lid=no
slept_with_lid_closed=no
idle_since=""
waiting_since=""
battery_closed_since=""
hot_since=""
was_enabled=""
was_caffeine=""
caff_pid=""
git_sync_pid=""
last_git_sync=""
if [ -f "$DATA_DIR/.last_git_sync" ]; then
  ts=$(cut -d'|' -f1 "$DATA_DIR/.last_git_sync" 2>/dev/null)
  [[ "$ts" =~ ^[0-9]+$ ]] && last_git_sync=$ts
fi
applied_start_at_login=""
last_lid=$(lid_closed && echo closed || echo open)

load_settings
log "started (data: $DATA_DIR)"

marker=$(login_marker)
if [ -n "$marker" ] && [ "$marker" != "$(cat "$DATA_DIR/.login" 2>/dev/null)" ]; then
  if [ -f "$DATA_DIR/.login" ] && [ "$TURN_ON_AT_LOGIN" = no ]; then
    set_setting ENABLED no
    set_setting KEEP_AWAKE_ALWAYS no
    set_setting KEEP_AWAKE_UNTIL ""
    log "new login — starting switched off"
  fi
  echo "$marker" > "$DATA_DIR/.login"
fi

# ── Main loop ───────────────────────────────────────────────────────────────

while true; do
  load_settings
  apply_start_at_login
  now=$(date +%s)
  until_epoch=""

  if lid_closed; then
    lid=closed
    if on_power; then battery_closed_since=""
    elif [ -z "$battery_closed_since" ]; then battery_closed_since=$now; fi
    if [ "$(heat_level)" -ge "$HEAT_LEVEL" ]; then
      [ -z "$hot_since" ] && hot_since=$now
    else
      hot_since=""
    fi
  else
    lid=open; battery_closed_since=""; hot_since=""
    holding_closed_lid=no; slept_with_lid_closed=no
  fi
  too_hot=no
  [ -n "$hot_since" ] && [ $((now - hot_since)) -ge 60 ] && too_hot=yes

  if [ "$lid" = closed ] && [ "$last_lid" = open ] && [ "$LOCK_SCREEN_WHEN_LID_CLOSES" = yes ]; then
    external_monitor || lock_screen
  fi
  last_lid=$lid

  if [ "$slept_with_lid_closed" = yes ]; then
    allow_sleep; stop_caffeinate
    write_status idle "Slept with lid closed — open the lid to resume"
    sleep "$CHECK_EVERY_SECONDS"; continue
  fi

  # Periodic git repo sync (runs while awake, even when sleep-blocking is off)
  maybe_git_sync

  if [ "$KEEP_AWAKE_ALWAYS" = yes ] && [ -n "$KEEP_AWAKE_UNTIL" ]; then
    until_epoch=$(date -j -f "%Y-%m-%dT%H:%M" "$KEEP_AWAKE_UNTIL" +%s 2>/dev/null)
    if [ -n "$until_epoch" ] && [ "$now" -ge "$until_epoch" ]; then
      set_setting KEEP_AWAKE_ALWAYS no
      set_setting KEEP_AWAKE_UNTIL ""
      KEEP_AWAKE_ALWAYS=no
      log "Keep Awake timer finished"
      notify "Keep Awake timer finished"
    fi
  fi

  if [ "$KEEP_AWAKE_ALWAYS" = yes ]; then
    [ "$was_caffeine" != yes ] && log "Keep Awake ON${KEEP_AWAKE_UNTIL:+ until $KEEP_AWAKE_UNTIL}"
    was_caffeine=yes
    if [ "$too_hot" = yes ] && [ "$holding_closed_lid" != monitor ]; then
      force_sleep "too hot with the lid closed"
      sleep "$CHECK_EVERY_SECONDS"; continue
    fi
    block_sleep
    start_caffeinate
    note_closed_lid "Keep Awake"
    if [ -n "$KEEP_AWAKE_UNTIL" ] && [ -n "$until_epoch" ]; then
      write_status caffeine "Keep Awake — $(pretty_duration $((until_epoch - now))) left"
    else
      write_status caffeine "Keep Awake — until you turn it off"
    fi
    sleep "$CHECK_EVERY_SECONDS"; continue
  fi
  if [ "$was_caffeine" = yes ]; then
    log "Keep Awake OFF"; was_caffeine=no; stop_caffeinate; idle_since=""
  fi

  if [ "$ENABLED" != "yes" ]; then
    [ "$was_enabled" != "no" ] && log "switched OFF"
    if [ "$holding_closed_lid" = yes ] && [ "$lid" = closed ]; then
      force_sleep "Sleep Guard switched off with the lid closed"
    fi
    allow_sleep
    was_enabled=no; holding_closed_lid=no
    write_status off "Off — Mac sleeps normally"
    sleep "$CHECK_EVERY_SECONDS"; continue
  fi
  [ "$was_enabled" = "no" ] && log "switched ON"
  was_enabled=yes

  agent_counts
  waiting_ok=no
  if [ "$working" -eq 0 ] && [ "$waiting" -gt 0 ]; then
    [ -z "$waiting_since" ] && { waiting_since=$now; log "agent waiting for input — holding ${WAIT_FOR_INPUT_MINUTES}m"; }
    [ $((now - waiting_since)) -lt $((WAIT_FOR_INPUT_MINUTES * 60)) ] && waiting_ok=yes
  else
    waiting_since=""
  fi
  active=no
  { [ "$working" -gt 0 ] || [ "$waiting_ok" = yes ]; } && active=yes

  reason=""
  if [ "$active" = no ]; then
    [ -z "$idle_since" ] && idle_since=$now
    if [ $((now - idle_since)) -ge "$WAIT_BEFORE_SLEEP_SECONDS" ]; then
      if [ "$waiting" -gt 0 ]; then reason="agent still waiting for your input"
      else reason="agents finished"; fi
    fi
  else
    idle_since=""
  fi
  if [ "$SLEEP_IN_LOW_POWER_MODE" = yes ] && low_power_mode; then reason="Low Power Mode is on"; fi
  if ! on_power; then
    pct=$(battery_percent)
    [ -n "$pct" ] && [ "$pct" -lt "$MIN_BATTERY_PERCENT" ] && reason="battery below ${MIN_BATTERY_PERCENT}%"
  fi
  if [ -n "$battery_closed_since" ] && [ $((now - battery_closed_since)) -ge "$LIMIT_SECONDS" ]; then
    reason="lid closed on battery for over ${BATTERY_LID_CLOSED_LIMIT_HOURS}h"
  fi
  if [ "$too_hot" = yes ] && [ "$holding_closed_lid" != monitor ]; then reason="too hot with the lid closed"; fi

  if [ "$active" = yes ] && [ -z "$reason" ]; then
    block_sleep
    note_closed_lid "$working working, $waiting waiting"
  elif [ -n "$reason" ]; then
    if [ "$holding_closed_lid" = yes ] && [ "$lid" = closed ]; then
      force_sleep "$reason"
      sleep "$CHECK_EVERY_SECONDS"; continue
    fi
    allow_sleep
  fi

  agents="$working agent"; [ "$working" -ne 1 ] && agents="${agents}s"
  if [ "$t3_working" -gt 0 ]; then
    if [ "$t3_working" = "$working" ]; then agents="$agents in T3 Code"
    else agents="$agents ($t3_working in T3 Code)"; fi
  fi
  if sleep_block_is_on; then
    if [ "$active" = no ]; then
      write_status awake "Agents idle — waiting for sleep delay"
    elif [ "$working" -gt 0 ]; then
      write_status awake "Keeping Mac awake — $agents working"
    else
      left=$((WAIT_FOR_INPUT_MINUTES * 60 - (now - ${waiting_since:-$now})))
      write_status awake "Waiting for your input — $(pretty_duration "$left") left"
    fi
  elif [ "$active" = yes ] && [ -n "$reason" ]; then
    write_status idle "Not keeping awake — $reason"
  elif [ "$active" = yes ]; then
    write_status idle "$agents working — about to keep awake"
  elif [ "$waiting" -gt 0 ]; then
    write_status idle "On — agent waiting for your input"
  elif [ "$watcher_available" = no ]; then
    write_status idle "On — no local T3 Code or Herdr connection"
  else
    write_status idle "On — no agents working"
  fi

  sleep "$CHECK_EVERY_SECONDS"
done
