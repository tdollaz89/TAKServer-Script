#!/usr/bin/env bash
# Terminal UI: what the person running the script sees.
#
# Quiet mode (default): every command's output goes to the log file only. The screen shows
# prompts, the plan, warnings, errors and a progress bar.
# Verbose mode (-v): everything is also echoed to the screen, as plain lines.
#
# File descriptors: 3 = the user's terminal, 5 = the keyboard. stdout/stderr = the log.

ui_init() {
  exec 3>&1 5<&0
  MAIN_PID=$$
  UI_QUIET=0 UI_ANIM=0 RENDER_PID='' PHASE_LABEL='' TASK_TEXT='' LOG_FILE=''
  if [[ -t 3 ]]; then
    C_RESET=$'\e[0m' C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_RED=$'\e[31m' C_GREEN=$'\e[32m'
    C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m' C_CYAN=$'\e[36m'
  else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
  fi
  if [[ $(locale charmap 2>/dev/null) == UTF-8 ]]; then
    G_OK='✔' G_FAIL='✘' G_WARN='!' G_FULL='█' G_EMPTY='░' G_SEP='·' G_SPIN='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
  else
    G_OK='+' G_FAIL='x' G_WARN='!' G_FULL='#' G_EMPTY='-' G_SEP='-' G_SPIN='|/-\'
  fi
}

# --- Log-only messages ------------------------------------------------------------------
_log_line() { printf '%s %s %s\n' "$(date '+%H:%M:%S')" "$1" "$2"; }
log() { _log_line '[*]' "$*"; }
ok()  { _log_line '[+]' "$*"; }

# --- Screen messages --------------------------------------------------------------------
# say LINE... — print lines on the terminal (above the progress bar).
say() {
  if [[ $UI_QUIET == 1 ]]; then
    progress_hold
    printf '%s\n' "$@" >&3
    progress_release
  else
    printf '%s\n' "$@"
  fi
}

warn() {
  _log_line '[!]' "$*"
  if [[ $UI_QUIET == 1 ]]; then say "  ${C_YELLOW}${G_WARN}${C_RESET} $*"; fi
}

die() {
  local msg=$*
  DIED=1
  progress_stop
  if [[ $UI_QUIET == 1 ]]; then
    printf '\n  %s%s %s%s\n' "$C_RED$C_BOLD" "$G_FAIL" "${PHASE_LABEL:+$PHASE_LABEL failed}" "$C_RESET" >&3
    printf '%s\n' "$msg" | sed 's/^/    /' >&3
    if [[ -n $TASK_TEXT ]]; then printf '    %swhile: %s%s\n' "$C_DIM" "$TASK_TEXT" "$C_RESET" >&3; fi
    printf '\n    %sLast lines of the log:%s\n' "$C_DIM" "$C_RESET" >&3
    tail -n 12 "$LOG_FILE" | sed "s/^/    ${C_DIM}|${C_RESET} /" >&3
    printf '\n    Full log: %s\n' "$LOG_FILE" >&3
    if [[ -n ${FAIL_HINT:-} ]]; then printf '    %s\n' "$FAIL_HINT" >&3; fi
    printf '\n' >&3
    _log_line '[x]' "$msg"
  else
    printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$msg" >&2
  fi
  exit 1
}

# EXIT trap: clean up the bar, and report exits that didn't go through die (e.g. set -u).
on_exit() {
  local rc=$?
  progress_stop
  if (( rc != 0 )) && [[ -z ${DIED:-} && $UI_QUIET == 1 ]]; then
    die "Stopped unexpectedly (exit code $rc)."
  fi
}

# --- Prompts (read from the keyboard even while stdin is /dev/null) ----------------------
# ask VAR "Question" — prompt using VAR's current value as the default. Skipped with --yes.
ask() {
  local var=$1 question=$2 current=${!1-} reply=''
  if [[ $ASSUME_YES == 1 ]]; then return 0; fi
  progress_hold
  printf '  %s %s[%s]%s: ' "$question" "$C_DIM" "$current" "$C_RESET" >&3
  read -r reply <&5 || true
  progress_release
  if [[ -n $reply ]]; then printf -v "$var" '%s' "$reply"; fi
}

confirm() {
  local reply=''
  if [[ $ASSUME_YES == 1 ]]; then return 0; fi
  progress_hold
  printf '  %s [y/N]: ' "$1" >&3
  read -r reply <&5 || true
  progress_release
  [[ $reply =~ ^[Yy] ]]
}

# choose "Prompt" COUNT DEFAULT — read a menu number into CHOICE, re-asking until valid.
choose() {
  local prompt=$1 count=$2 default=$3 reply
  while true; do
    printf '  %s [%s]: ' "$prompt" "$default" >&3
    reply=''
    read -r reply <&5 || true
    CHOICE=${reply:-$default}
    if [[ $CHOICE =~ ^[0-9]+$ ]] && (( CHOICE >= 1 && CHOICE <= count )); then return 0; fi
    printf '  %sEnter a number from 1 to %d.%s\n' "$C_YELLOW" "$count" "$C_RESET" >&3
  done
}

section() { say '' "${C_BOLD}$*${C_RESET}"; }

# --- Progress ---------------------------------------------------------------------------
# phase "Name" WEIGHT — start a stage of the build. Weights add up to 100.
# task "What's happening" — update the text next to the bar (and the log).
PCT=0 PHASE_BASE=0 PHASE_WEIGHT=0

phase() {
  phase_done
  PHASE_BASE=$((PHASE_BASE + PHASE_WEIGHT))
  PHASE_WEIGHT=$2 PCT=$PHASE_BASE PHASE_LABEL=$1 TASK_TEXT=''
  printf -v PHASE_T0 '%(%s)T' -1
  printf '\n==> %s\n' "$1"
  if [[ $UI_QUIET == 1 && $UI_ANIM == 0 ]]; then say "  ... $1"; fi
  _progress_write
}

task() {
  TASK_TEXT=$*
  log "$*"
  # Each task moves the bar a third of the way to the end of the phase.
  local end=$((PHASE_BASE + PHASE_WEIGHT))
  PCT=$((PCT + (end - PCT) / 3))
  _progress_write
}

phase_done() {
  [[ -n $PHASE_LABEL ]] || return 0
  local now
  printf -v now '%(%s)T' -1
  if [[ $UI_QUIET == 1 ]]; then
    say "  ${C_GREEN}${G_OK}${C_RESET} $PHASE_LABEL ${C_DIM}($(_fmt_secs $((now - PHASE_T0))))${C_RESET}"
  fi
  PHASE_LABEL=''
}

progress_start() {
  PROGRESS_FILE=$(mktemp)
  _progress_write
  if [[ $UI_ANIM == 1 ]]; then
    printf '\e[?25l' >&3
    _render_loop &
    RENDER_PID=$!
  fi
}

progress_stop() {
  if [[ -n ${RENDER_PID:-} ]]; then
    kill -CONT "$RENDER_PID" 2>/dev/null || true
    kill "$RENDER_PID" 2>/dev/null || true
    wait "$RENDER_PID" 2>/dev/null || true
    RENDER_PID=''
    printf '\r\e[K\e[?25h' >&3
  fi
}

# Pause the bar while printing or prompting, so lines don't get mixed up.
progress_hold() {
  if [[ -n ${RENDER_PID:-} ]]; then
    kill -STOP "$RENDER_PID" 2>/dev/null || true
    printf '\r\e[K\e[?25h' >&3
  fi
}
progress_release() {
  if [[ -n ${RENDER_PID:-} ]]; then
    printf '\e[?25l' >&3
    kill -CONT "$RENDER_PID" 2>/dev/null || true
  fi
}

_progress_write() {
  [[ -n ${PROGRESS_FILE:-} ]] || return 0
  printf -v TASK_T0 '%(%s)T' -1
  printf '%s\n%s\n%s\n%s\n' "$PCT" "$PHASE_LABEL" "$TASK_TEXT" "$TASK_T0" > "$PROGRESS_FILE.tmp"
  mv -f "$PROGRESS_FILE.tmp" "$PROGRESS_FILE"
}

_fmt_secs() {
  if (( $1 >= 60 )); then printf '%dm %02ds' $(($1 / 60)) $(($1 % 60)); else printf '%ds' "$1"; fi
}

_render_loop() {
  trap - ERR
  set +e
  local cols width=16 i=0 pct label text t0 now filled bar frame line info k
  cols=$(stty size <&5 2>/dev/null | cut -d' ' -f2)
  if [[ ! ${cols:-} =~ ^[0-9]+$ ]] || (( cols < 60 )); then cols=80; fi
  while kill -0 "$MAIN_PID" 2>/dev/null; do
    { IFS= read -r pct; IFS= read -r label; IFS= read -r text; IFS= read -r t0; } < "$PROGRESS_FILE"
    printf -v now '%(%s)T' -1
    filled=$(( ${pct:-0} * width / 100 ))
    bar=''
    for ((k = 0; k < width; k++)); do
      if (( k < filled )); then bar+=$G_FULL; else bar+=$G_EMPTY; fi
    done
    frame=${G_SPIN:i % ${#G_SPIN}:1}
    info="$label${text:+ $G_SEP $text}"
    # 36 = width of everything before the text; keep the line on one row.
    if (( ${#info} > cols - 36 )); then info="${info:0:cols-39}..."; fi
    printf -v line '\r\e[K  %s%s%s [%s] %3d%%  %s%6s%s  %s' "$C_CYAN" "$frame" "$C_RESET" "$bar" "${pct:-0}" \
      "$C_DIM" "$(_fmt_secs $((now - ${t0:-now})))" "$C_RESET" "$info"
    printf '%s' "$line" >&3
    i=$((i + 1))
    sleep 0.15
  done
}
