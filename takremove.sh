#!/usr/bin/env bash
# takremove.sh — completely remove TAK Server from this machine, so takbuild.sh can start fresh.
#
#   sudo ./takremove.sh             # shows what it found, asks you to type "remove"
#   sudo ./takremove.sh -y          # no questions
#
# Removes native installs (package, /opt/tak, services, tak user, SELinux policy, TAK's database)
# and Docker installs (containers, images, networks, /opt/tak-docker including database folders).
# Certificates and CoreConfig are backed up first unless --no-backup.
# Leaves alone: Docker itself, Java, the PostgreSQL/Temurin package repos, and builder output/ folders.

set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
for lib in "$SCRIPT_DIR"/lib/*.sh; do source "$lib"; done

usage() {
  cat >&3 <<EOF
Usage: sudo $0 [options]

  -c, --config FILE     Config used for the build (only needed if it changed DOCKER_BASE_DIR / DOCKER_DB_DIR)
  -y, --yes             No questions
      --no-backup       Don't save certificates and CoreConfig before deleting
      --purge-postgres  Always remove PostgreSQL completely (packages and all its data)
      --keep-postgres   Never remove PostgreSQL; only drop TAK's database (cot) and user
  -v, --verbose         Show every command's output instead of the progress bar
  -h, --help            Show this help
EOF
}

parse_args() {
  CONFIG_FILE='' ASSUME_YES=0 BACKUP=1 PG_CHOICE=auto VERBOSE=0
  while (( $# )); do
    case $1 in
      -c|--config)      CONFIG_FILE=${2:?--config needs a file}; shift ;;
      -y|--yes)         ASSUME_YES=1 ;;
      --no-backup)      BACKUP=0 ;;
      --purge-postgres) PG_CHOICE=purge ;;
      --keep-postgres)  PG_CHOICE=keep ;;
      -v|--verbose)     VERBOSE=1 ;;
      -h|--help)        usage; exit 0 ;;
      *)                usage; die "Unknown option: $1" ;;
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
  WORK_DIR=$SCRIPT_DIR/output/$(hostname -s)-removed-$(date +%Y%m%d-%H%M%S)
}

setup_logging() {
  mkdir -p "$WORK_DIR"
  LOG_FILE=$WORK_DIR/takremove.log
  if [[ $VERBOSE == 1 ]]; then
    exec > >(tee -a "$LOG_FILE") 2>&1
  else
    exec >>"$LOG_FILE" 2>&1
    UI_QUIET=1
    if [[ -t 3 ]]; then UI_ANIM=1; fi
  fi
  exec </dev/null
  trap 'die "A command failed (exit code $?, line $LINENO): $BASH_COMMAND"' ERR
  trap on_exit EXIT
  trap 'die "Interrupted"' INT TERM
}

# --- What's on this machine -------------------------------------------------------------

tak_packages() {
  if [[ $PKG_TYPE == deb ]]; then
    dpkg-query -W -f='${Package} ${Status}\n' 'takserver*' 2>/dev/null | awk '$NF == "installed" {print $1}' || true
  else
    rpm -qa --qf '%{NAME}\n' 'takserver*' 2>/dev/null || true
  fi
}

pg_packages() {
  if [[ $PKG_TYPE == deb ]]; then
    dpkg-query -W -f='${Package} ${Status}\n' 'postgresql*' 'postgis*' 2>/dev/null | awk '$NF == "installed" {print $1}' || true
  else
    rpm -qa --qf '%{NAME}\n' 'postgresql*' 'postgis*' 2>/dev/null || true
  fi
}

pg_data_dirs() {
  local d
  for d in /var/lib/postgresql /etc/postgresql /var/log/postgresql /var/lib/pgsql; do
    if [[ -e $d ]]; then echo "$d"; fi
  done
}

psql_as_postgres() { (cd /tmp && sudo -u postgres psql -v ON_ERROR_STOP=1 -Atc "$1"); }

tak_units() {
  systemctl list-unit-files 'takserver*' --no-legend 2>/dev/null | awk '{print $1}' || true
}

detect_install() {
  NATIVE_PKGS=$(tak_packages)
  NATIVE_UNITS=$(tak_units)
  HAS_OPT_TAK=0; [[ -d /opt/tak ]] && HAS_OPT_TAK=1
  HAS_TAK_USER=0; id tak >/dev/null 2>&1 && HAS_TAK_USER=1
  SELINUX_MODS=''
  if command -v semodule >/dev/null && command -v selinuxenabled >/dev/null && selinuxenabled; then
    SELINUX_MODS=$(semodule -l 2>/dev/null | awk '{print $1}' | grep -i takserver || true)
  fi

  DOCKER_CONTAINERS='' DOCKER_IMAGES='' DOCKER_NETWORKS=''
  if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    DOCKER_CONTAINERS=$(docker ps -a --format '{{.Names}}' | grep -E '^takserver(-db)?-' || true)
    DOCKER_IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^takserver(-db)?:' || true)
    DOCKER_NETWORKS=$(docker network ls --format '{{.Name}}' | grep -E '^takserver-' || true)
  fi
  DOCKER_DIRS=''
  if [[ -d $DOCKER_BASE_DIR ]]; then DOCKER_DIRS=$DOCKER_BASE_DIR; fi
  if [[ -n $DOCKER_DB_DIR && -d $DOCKER_DB_DIR && $DOCKER_DB_DIR != "$DOCKER_BASE_DIR"/* ]]; then
    DOCKER_DIRS+=" $DOCKER_DB_DIR"
  fi

  HAS_NATIVE=0
  if [[ -n $NATIVE_PKGS$NATIVE_UNITS$SELINUX_MODS ]] || (( HAS_OPT_TAK || HAS_TAK_USER )); then HAS_NATIVE=1; fi
  HAS_DOCKER=0
  if [[ -n $DOCKER_CONTAINERS$DOCKER_IMAGES$DOCKER_NETWORKS$DOCKER_DIRS ]]; then HAS_DOCKER=1; fi

  log "native=$HAS_NATIVE pkgs=[$NATIVE_PKGS] units=[$NATIVE_UNITS] selinux=[$SELINUX_MODS] docker=$HAS_DOCKER containers=[$DOCKER_CONTAINERS] images=[$DOCKER_IMAGES] dirs=[$DOCKER_DIRS]"
}

# PostgreSQL comes in with the native package. Remove it entirely when TAK is its only user;
# otherwise drop just TAK's database so other apps keep theirs.
decide_postgres() {
  PG_PKGS='' PG_ACTION=none PG_OTHER_DBS=''
  [[ $HAS_NATIVE == 1 ]] || return 0
  PG_PKGS=$(pg_packages)
  [[ -n $PG_PKGS || -n $(pg_data_dirs) ]] || return 0

  case $PG_CHOICE in
    purge) PG_ACTION=purge; return 0 ;;
    keep)  PG_ACTION=drop;  return 0 ;;
  esac

  local dbs
  if dbs=$(psql_as_postgres "SELECT datname FROM pg_database WHERE datname NOT IN ('postgres','template0','template1','cot')" 2>/dev/null); then
    if [[ -z $dbs ]]; then
      PG_ACTION=purge
    else
      PG_ACTION=drop
      PG_OTHER_DBS=${dbs//$'\n'/, }
    fi
  elif [[ $ASSUME_YES == 1 ]]; then
    PG_ACTION=keep-unknown
  else
    say "" "  PostgreSQL is installed but not running, so I can't check whether anything besides TAK uses it."
    if confirm "Remove PostgreSQL completely (packages and all its data)?"; then PG_ACTION=purge; else PG_ACTION=keep-unknown; fi
  fi
}

show_plan() {
  local lines=("" "${C_BOLD}This will permanently remove:${C_RESET}")
  if [[ $HAS_NATIVE == 1 ]]; then
    [[ -n $NATIVE_PKGS ]]   && lines+=("    Packages:      ${NATIVE_PKGS//$'\n'/, }$(r=$(installed_release); [[ -n $r ]] && echo "  (TAK Server $r)")")
    [[ -n $NATIVE_UNITS ]]  && lines+=("    Services:      ${NATIVE_UNITS//$'\n'/, }")
    (( HAS_OPT_TAK ))       && lines+=("    Files:         /opt/tak (config, certificates, logs)")
    (( HAS_TAK_USER ))      && lines+=("    User:          tak")
    [[ -n $SELINUX_MODS ]]  && lines+=("    SELinux:       ${SELINUX_MODS//$'\n'/, }")
    case $PG_ACTION in
      purge)        lines+=("    PostgreSQL:    everything — packages ${PG_PKGS//$'\n'/, } and all data in $(pg_data_dirs | paste -sd' ' -)") ;;
      drop)         lines+=("    PostgreSQL:    TAK's database (cot) and user (martiuser) only${PG_OTHER_DBS:+ — kept because other databases exist: $PG_OTHER_DBS}") ;;
      keep-unknown) lines+=("    PostgreSQL:    ${C_YELLOW}left installed${C_RESET} (couldn't check it). Re-run with --purge-postgres for a truly clean start.") ;;
    esac
  fi
  if [[ $HAS_DOCKER == 1 ]]; then
    [[ -n $DOCKER_CONTAINERS ]] && lines+=("    Containers:    ${DOCKER_CONTAINERS//$'\n'/, }")
    [[ -n $DOCKER_IMAGES ]]     && lines+=("    Images:        ${DOCKER_IMAGES//$'\n'/, }")
    [[ -n $DOCKER_NETWORKS ]]   && lines+=("    Networks:      ${DOCKER_NETWORKS//$'\n'/, }")
    [[ -n $DOCKER_DIRS ]]       && lines+=("    Files:         $DOCKER_DIRS (TAK files and database data)")
  fi
  if [[ $BACKUP == 1 ]]; then
    lines+=("" "  Certificates and CoreConfig are backed up to $WORK_DIR/backup first.")
  else
    lines+=("" "  ${C_YELLOW}No backup${C_RESET} (--no-backup): the CA and all certificates will be gone for good.")
  fi
  lines+=("  Kept: Docker, Java, package repos, and earlier builds in output/ (their certs stop working)." "")
  say "${lines[@]}"
}

confirm_removal() {
  [[ $ASSUME_YES == 1 ]] && return 0
  local reply=''
  printf '  Type %sremove%s to continue: ' "$C_BOLD" "$C_RESET" >&3
  read -r reply <&5 || true
  if [[ $reply != remove ]]; then
    rm -rf "$WORK_DIR"
    say "" "  Cancelled — nothing was removed." ""
    exit 0
  fi
}

# --- Removal steps ----------------------------------------------------------------------

backup_files() {
  local d dest
  task "Backing up certificates and CoreConfig"
  if [[ -d /opt/tak ]]; then
    dest=$WORK_DIR/backup/native
    mkdir -p "$dest"
    [[ -d /opt/tak/certs/files ]] && cp -a /opt/tak/certs/files "$dest/certs"
    for f in CoreConfig.xml UserAuthenticationFile.xml; do
      [[ -f /opt/tak/$f ]] && cp -a "/opt/tak/$f" "$dest/"
    done
  fi
  if [[ -d $DOCKER_BASE_DIR ]]; then
    while IFS= read -r d; do
      dest=$WORK_DIR/backup/docker-$(basename "$(dirname "$(dirname "$d")")")
      mkdir -p "$dest"
      cp -a "$d/certs/files" "$dest/certs" 2>/dev/null || true
      cp -a "$d/CoreConfig.xml" "$d/UserAuthenticationFile.xml" "$dest/" 2>/dev/null || true
    done < <(find "$DOCKER_BASE_DIR" -maxdepth 4 -type d -name tak -path '*/tak' | while read -r t; do [[ -f $t/version.txt ]] && echo "$t"; done)
  fi
  if [[ -d $WORK_DIR/backup ]]; then
    chmod -R go-rwx "$WORK_DIR/backup"
    ok "Backup saved to $WORK_DIR/backup"
  fi
}

stop_services() {
  local u
  task "Stopping TAK Server services"
  for u in $NATIVE_UNITS; do
    systemctl disable --now "$u" || warn "Could not stop $u"
  done
  # Anything still running as tak (e.g. started by hand) holds files open.
  if (( HAS_TAK_USER )); then pkill -u tak || true; sleep 2; pkill -9 -u tak || true; fi
}

drop_tak_database() {
  task "Dropping TAK's database"
  if psql_as_postgres "DROP DATABASE IF EXISTS cot" && psql_as_postgres "DROP ROLE IF EXISTS martiuser"; then
    ok "Dropped database cot and role martiuser"
  else
    warn "Could not drop TAK's database (cot). If the next build has database errors, re-run with --purge-postgres."
  fi
}

remove_packages() {
  [[ -n $NATIVE_PKGS ]] || return 0
  task "Removing the TAK Server package"
  # shellcheck disable=SC2086
  if [[ $PKG_TYPE == deb ]]; then
    # Keep PostgreSQL from being autoremoved as an unused dependency unless we're purging it.
    if [[ $PG_ACTION != purge && -n $PG_PKGS ]]; then apt-mark manual $PG_PKGS || true; fi
    DEBIAN_FRONTEND=noninteractive apt-get purge -y $NATIVE_PKGS
  elif [[ $PG_ACTION == purge ]]; then
    dnf -y remove $NATIVE_PKGS
  else
    dnf -y remove $NATIVE_PKGS --setopt=clean_requirements_on_remove=false
  fi
}

purge_postgres() {
  local units
  task "Removing PostgreSQL"
  units=$(systemctl list-units 'postgresql*' --all --no-legend --plain 2>/dev/null | awk '{print $1}' || true)
  # shellcheck disable=SC2086
  if [[ -n $units ]]; then systemctl disable --now $units || true; fi
  PG_PKGS=$(pg_packages)
  # shellcheck disable=SC2086
  if [[ -n $PG_PKGS ]]; then
    if [[ $PKG_TYPE == deb ]]; then
      DEBIAN_FRONTEND=noninteractive apt-get purge -y $PG_PKGS
    else
      dnf -y remove $PG_PKGS
    fi
  fi
  task "Deleting PostgreSQL data"
  local d
  for d in $(pg_data_dirs); do rm -rf "$d"; done
  if id postgres >/dev/null 2>&1; then userdel postgres || true; fi
  if getent group postgres >/dev/null; then groupdel postgres || true; fi
}

remove_native_leftovers() {
  local m f
  for m in $SELINUX_MODS; do
    task "Removing SELinux module $m"
    semodule -r "$m" || warn "Could not remove SELinux module $m"
  done

  task "Deleting /opt/tak and leftover service files"
  rm -rf /opt/tak
  for f in /etc/systemd/system/takserver* /usr/lib/systemd/system/takserver* /lib/systemd/system/takserver* /etc/init.d/takserver*; do
    if [[ -e $f ]]; then rm -rf "$f"; fi
  done
  systemctl daemon-reload
  systemctl reset-failed 'takserver*' 2>/dev/null || true

  if id tak >/dev/null 2>&1; then
    task "Removing the tak user"
    userdel tak || warn "Could not remove user tak"
  fi
  if getent group tak >/dev/null; then groupdel tak || true; fi

  if [[ $PKG_TYPE == deb ]]; then
    task "Removing packages nothing needs any more"
    DEBIAN_FRONTEND=noninteractive apt-get autoremove -y || true
  fi
}

remove_docker() {
  local c i n
  if [[ -n $DOCKER_CONTAINERS ]]; then
    task "Removing TAK containers"
    for c in $DOCKER_CONTAINERS; do docker rm -f "$c"; done
  fi
  if [[ -n $DOCKER_IMAGES ]]; then
    task "Removing TAK images"
    for i in $DOCKER_IMAGES; do docker rmi -f "$i" || warn "Could not remove image $i"; done
    docker image prune -f || true
  fi
  if [[ -n $DOCKER_NETWORKS ]]; then
    task "Removing TAK networks"
    for n in $DOCKER_NETWORKS; do docker network rm "$n" || warn "Could not remove network $n"; done
  fi
  if [[ -n $DOCKER_DIRS ]]; then
    task "Deleting TAK files and database data"
    # shellcheck disable=SC2086
    rm -rf $DOCKER_DIRS
  fi
}

verify_clean() {
  local left=()
  task "Checking nothing is left"
  [[ -n $(tak_packages) ]] && left+=("package: $(tak_packages | tr '\n' ' ')")
  [[ -d /opt/tak ]] && left+=("/opt/tak")
  id tak >/dev/null 2>&1 && left+=("user tak")
  [[ -n $(tak_units) ]] && left+=("services: $(tak_units | tr '\n' ' ')")
  if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
    [[ -n $(docker ps -a --format '{{.Names}}' | grep -E '^takserver(-db)?-' || true) ]] && left+=("docker containers")
  fi
  [[ -d $DOCKER_BASE_DIR ]] && left+=("$DOCKER_BASE_DIR")
  if (( ${#left[@]} )); then
    die "Some TAK Server pieces are still here: ${left[*]}
Check the log, remove them by hand, or re-run this script."
  fi
}

finish() {
  phase_done
  progress_stop
  if [[ -n ${SUDO_USER:-} ]]; then chown -R "$SUDO_USER" "$WORK_DIR"; fi
  local lines=("" "${C_GREEN}${C_BOLD}${G_OK} TAK Server has been removed.${C_RESET}" "")
  if [[ -d $WORK_DIR/backup ]]; then lines+=("  Backup:     $WORK_DIR/backup  (private keys — keep it safe or delete it)"); fi
  lines+=("  Log:        $LOG_FILE")
  if [[ $PG_ACTION == keep-unknown ]]; then
    lines+=("  ${C_YELLOW}${G_WARN}${C_RESET} PostgreSQL was left installed. If the next build has database trouble, run: sudo $0 --purge-postgres")
  fi
  lines+=("" "  Start fresh with:  sudo $SCRIPT_DIR/takbuild.sh" "")
  say "${lines[@]}"
}

main() {
  ui_init
  parse_args "$@"
  require_root "$@"
  load_config
  setup_logging

  say "" "${C_BOLD}TAK Server Removal${C_RESET}"
  detect_system
  detect_install
  if [[ $HAS_NATIVE == 0 && $HAS_DOCKER == 0 ]]; then
    rm -rf "$WORK_DIR"
    say "" "  No TAK Server found on this machine — nothing to remove." ""
    exit 0
  fi
  decide_postgres
  show_plan
  confirm_removal

  progress_start
  if [[ $BACKUP == 1 ]]; then
    phase "Backing up certificates" 5
    backup_files
  fi
  if [[ $HAS_DOCKER == 1 ]]; then
    phase "Removing the Docker install" 35
    remove_docker
  fi
  if [[ $HAS_NATIVE == 1 ]]; then
    phase "Removing the native install" 35
    stop_services
    if [[ $PG_ACTION == drop ]]; then drop_tak_database; fi
    remove_packages
    remove_native_leftovers
    if [[ $PG_ACTION == purge ]]; then
      phase "Removing PostgreSQL" 20
      purge_postgres
    fi
  fi
  phase "Checking" 5
  verify_clean
  finish
}

main "$@"
