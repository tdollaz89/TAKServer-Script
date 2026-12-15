#!/usr/bin/env bash
# takbuild.sh — build a TAK Server from scratch on this machine.
#
#   sudo ./takbuild.sh                          # interactive: pick version, answer prompts
#   sudo ./takbuild.sh -c config/my.conf        # use a saved config (still prompts for blanks)
#   sudo ./takbuild.sh -c config/my.conf -y     # fully unattended
#
# Re-running is safe: existing packages, containers and certs are detected and kept.

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for lib in "$SCRIPT_DIR"/lib/*.sh; do source "$lib"; done

usage() {
  cat >&3 <<EOF
Usage: sudo $0 [options]

  -c, --config FILE     Settings file (layered on top of config/default.conf)
  -V, --version VER     TAK Server version to install, e.g. 5.9 (skips the version menu)
  -i, --installer FILE  Installer to use (skips the version and installer menus)
  -y, --yes             No prompts — use config values / newest installer
  -v, --verbose         Show every command's output instead of the progress bar
      --force-certs     Back up existing certs and generate a new CA + certs
  -h, --help            Show this help
EOF
}

parse_args() {
  CONFIG_FILE='' CLI_INSTALLER='' CLI_VERSION='' ASSUME_YES=0 FORCE_CERTS=0 VERBOSE=0
  while (( $# )); do
    case $1 in
      -c|--config)    CONFIG_FILE=${2:?--config needs a file}; shift ;;
      -V|--version)   CLI_VERSION=${2:?--version needs a version, e.g. 5.9}; shift ;;
      -i|--installer) CLI_INSTALLER=${2:?--installer needs a file}; shift ;;
      -y|--yes)       ASSUME_YES=1 ;;
      -v|--verbose)   VERBOSE=1 ;;
      --force-certs)  FORCE_CERTS=1 ;;
      -h|--help)      usage; exit 0 ;;
      *)              usage; die "Unknown option: $1" ;;
    esac
    shift
  done
}

load_config() {
  source "$SCRIPT_DIR/config/default.conf"
  if [[ -n $CONFIG_FILE ]]; then
    [[ -f $CONFIG_FILE ]] || die "Config not found: $CONFIG_FILE"
    source "$CONFIG_FILE"
  fi
  if [[ -n $CLI_INSTALLER ]]; then INSTALLER=$CLI_INSTALLER; fi
  if [[ -n $CLI_VERSION ]]; then TAK_VERSION=$CLI_VERSION; fi
  if [[ -n $TAK_VERSION && ! $TAK_VERSION =~ ^[0-9]+\.[0-9]+$ ]]; then
    die "TAK_VERSION should look like 5.9 (got '$TAK_VERSION')"
  fi
  OUTPUT_DIR=${OUTPUT_DIR:-$SCRIPT_DIR/output/$(hostname -s)-$(date +%Y%m%d-%H%M%S)}
}

# Quiet (default): command output goes to the log only; the screen gets the progress bar.
# Verbose: everything is echoed to the screen too, like a classic install script.
setup_logging() {
  mkdir -p "$OUTPUT_DIR"
  LOG_FILE=$OUTPUT_DIR/takbuild.log
  if [[ $VERBOSE == 1 ]]; then
    exec > >(tee -a "$LOG_FILE") 2>&1
  else
    exec >>"$LOG_FILE" 2>&1
    UI_QUIET=1
    if [[ -t 3 ]]; then UI_ANIM=1; fi
  fi
  exec </dev/null   # nothing may wait for keyboard input unseen; prompts read fd 5
  trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR
  trap on_exit EXIT
  trap 'die "Interrupted"' INT TERM
  log "takbuild started: $0 ${ARGS[*]:-}"
}

on_error() {
  die "A command failed (exit code $1, takbuild.sh/lib line $2):
  $3"
}

prompt_settings() {
  SERVER_ADDRESS=${SERVER_ADDRESS:-$(primary_ip)}
  if [[ $ASSUME_YES != 1 ]]; then section "Settings ${C_DIM}(Enter keeps the value in brackets)${C_RESET}"; fi
  ask SERVER_ADDRESS  "Address clients connect to (public IP/DNS for cloud)"
  ask CONNECTION_NAME "Connection name shown in ATAK"
  ask USERS           "Client usernames (space separated)"
  ask USER_GROUPS     "Groups for those users (blank = none)"
  ask CERT_PASS       "Certificate password"
  ask CA_NAME         "Root CA name"
  ask INTERMEDIATE_CA_NAME "Intermediate CA name, signs client certs (- = root signs them)"
  if [[ $INTERMEDIATE_CA_NAME == - ]]; then INTERMEDIATE_CA_NAME=''; fi
  ask CERT_STATE      "Cert state/province"
  ask CERT_CITY       "Cert city"
  ask CERT_ORG        "Cert organization"
  ask CERT_OU         "Cert organizational unit"

  local name u
  for name in SERVER_ADDRESS CONNECTION_NAME CERT_PASS CA_NAME CERT_COUNTRY CERT_STATE CERT_CITY CERT_ORG CERT_OU; do
    validate_text "$name" "${!name}"
  done
  validate_username "$SERVER_CERT_NAME"
  [[ -n $USERS ]] || die "USERS must list at least one client"
  for u in $USERS $USER_GROUPS; do validate_username "$u"; done
  if [[ -n $INTERMEDIATE_CA_NAME ]]; then
    validate_username "$INTERMEDIATE_CA_NAME"
    for u in "$CA_NAME" "$SERVER_CERT_NAME" admin $USERS; do
      if [[ $u == "$INTERMEDIATE_CA_NAME" ]]; then die "INTERMEDIATE_CA_NAME must differ from the root CA, server and user names"; fi
    done
  fi
  if (( ${#CERT_PASS} < 6 )); then die "CERT_PASS must be at least 6 characters"; fi
  if [[ $CERT_PASS == atakatak ]]; then warn "Using TAK's default cert password 'atakatak' — fine for a lab, change it for real use."; fi
}

show_plan() {
  local action='' service
  if [[ $INSTALL_MODE == docker ]]; then
    service="docker containers"
  else
    service=$TAK_SERVICE
    case $INSTALL_ACTION in
      keep)    action="already installed — keeping it" ;;
      upgrade) action="upgrade from $EXISTING_RELEASE$([[ $NEEDS_DB_UPGRADE == 1 ]] && echo ", migrates the database to PostgreSQL $PG_VER (asks questions)")" ;;
    esac
  fi
  local lines=("" "${C_BOLD}About to build:${C_RESET}"
    "    TAK Server:    $TAK_RELEASE  ${C_DIM}(Java $JAVA_VER, PostgreSQL $PG_VER)${C_RESET}"
    "    Installer:     $(basename "$INSTALLER")  ($INSTALL_MODE)")
  if [[ -n $action ]]; then lines+=("    Existing:      $action"); fi
  lines+=(
    "    Machine:       $OS_NAME, $CPU_CORES cores, ${RAM_GB} GB RAM"
    "    Service:       $service"
    "    Clients use:   $SERVER_ADDRESS:8089 (TLS)"
    "    Users:         $USERS$([[ -n $USER_GROUPS ]] && echo "  → groups: $USER_GROUPS")"
    "    Client certs:  signed by $([[ -n $INTERMEDIATE_CA_NAME ]] && echo "intermediate CA $INTERMEDIATE_CA_NAME" || echo "root CA $CA_NAME")"
    "    Firewall:      $([[ $CONFIGURE_FIREWALL == 1 ]] && echo "open $(firewall_summary)" || echo "unchanged")"
    "    Output:        $OUTPUT_DIR"
    "")
  say "${lines[@]}"
}

finish() {
  phase_done
  progress_stop
  if [[ -n ${SUDO_USER:-} ]]; then chown -R "$SUDO_USER" "$OUTPUT_DIR"; fi
  local cloud=''
  if [[ $CONFIGURE_FIREWALL == 1 ]]; then
    cloud="  Cloud server? Also open $(firewall_summary) in the provider's security group."
  fi
  say "" \
    "${C_GREEN}${C_BOLD}${G_OK} TAK Server $TAK_RELEASE is up.${C_RESET}" \
    "" \
    "  Admin UI:   https://$SERVER_ADDRESS:8443   (import admin/admin.p12 into your browser, password: $CERT_PASS)" \
    "  Clients:    import packages/<user>.zip in ATAK / WinTAK / iTAK" \
    "  Files:      $OUTPUT_DIR" \
    "  Build log:  $LOG_FILE" \
    "  TAK logs:   $TAK_DIR/logs/" \
    "" \
    "  Copy the files to your Mac with:" \
    "    scp -r ${SUDO_USER:-root}@$SERVER_ADDRESS:$OUTPUT_DIR ." \
    "$cloud"
}

main() {
  ARGS=("$@")
  ui_init
  parse_args "$@"
  require_root "$@"
  load_config
  setup_logging

  say "" "${C_BOLD}TAK Server Builder${C_RESET}"
  detect_system
  choose_version
  select_installer
  check_system
  prompt_settings
  show_plan
  confirm "Proceed?" || die "Aborted"
  say "" "  ${C_DIM}Details are logged to $LOG_FILE${C_RESET}" ""

  progress_start
  phase "Preparing the system" 20
  if [[ $INSTALL_MODE == docker ]]; then prepare_docker; else prepare_native; fi

  phase "Installing TAK Server $TAK_VERSION" 25
  if [[ $INSTALL_MODE == docker ]]; then install_docker; else install_native; fi

  phase "Creating certificates" 10
  configure_cert_metadata
  generate_certs
  configure_coreconfig

  phase "Starting TAK Server" 30
  if [[ $INSTALL_MODE == docker ]]; then restart_docker; else restart_native; fi
  wait_for_tak

  phase "Registering users" 5
  register_users

  phase "Building client data packages" 5
  build_packages

  phase "Configuring the firewall" 5
  open_firewall

  finish
}

main "$@"
