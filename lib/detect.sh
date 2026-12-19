#!/usr/bin/env bash
# Detect OS, architecture and hardware, and pick sensible defaults for this box.

detect_system() {
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release — is this Linux?"
  OS_ID=$(. /etc/os-release && echo "${ID:-unknown}")
  OS_NAME=$(. /etc/os-release && echo "${PRETTY_NAME:-$OS_ID}")
  OS_VERSION=$(. /etc/os-release && echo "${VERSION_ID:-0}")
  OS_MAJOR=${OS_VERSION%%.*}
  ARCH=$(uname -m)
  CPU_CORES=$(nproc)
  RAM_GB=$(awk '/MemTotal/ { printf "%d", $2 / 1024 / 1024 + 0.5 }' /proc/meminfo)
  DISK_FREE_GB=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
  IS_PI=0
  if grep -qai 'raspberry pi' /proc/device-tree/model 2>/dev/null; then IS_PI=1; fi

  case $OS_ID in
    ubuntu|debian|raspbian) OS_FAMILY=debian; PKG_TYPE=deb ;;
    rocky|rhel|almalinux)   OS_FAMILY=rhel;   PKG_TYPE=rpm ;;
    centos)                 die "CentOS 7 is end-of-life and not supported by this script. Use Rocky 8/9 or Ubuntu 22.04." ;;
    *)                      die "Unsupported OS: $OS_NAME" ;;
  esac

  log "OS: $OS_NAME ($ARCH), Pi=$IS_PI. Hardware: $CPU_CORES cores, ${RAM_GB} GB RAM, ${DISK_FREE_GB} GB free on /"
  say "  ${C_DIM}This machine:${C_RESET} $OS_NAME ($ARCH)$([[ $IS_PI == 1 ]] && echo ', Raspberry Pi') $G_SEP $CPU_CORES cores $G_SEP ${RAM_GB} GB RAM $G_SEP ${DISK_FREE_GB} GB free"
}

# Check this machine against the chosen version's supported list and the guide's minimums.
check_system() {
  if ! os_supported_for "$TAK_VERSION"; then
    warn "$OS_NAME is not supported by TAK Server $TAK_VERSION (supported: $(supported_os_text "$TAK_VERSION"))."
    confirm "Continue anyway?" || die "Aborted"
  fi

  if (( CPU_CORES < 4 )); then warn "TAK recommends 4+ CPU cores (found $CPU_CORES)."; fi
  if (( RAM_GB < 8 ));    then warn "TAK recommends 8 GB RAM (found ${RAM_GB} GB)."; fi
  if (( DISK_FREE_GB < 40 )); then warn "TAK recommends 40 GB disk (found ${DISK_FREE_GB} GB free)."; fi

  # Low-resource boxes run only the messaging + API services (no plugin service).
  if [[ $TAK_SERVICE == auto ]]; then
    SERVICE_AUTO=1
    if [[ $IS_PI == 1 ]]; then
      TAK_SERVICE=takserver-noplugins SERVICE_REASON="Raspberry Pi"
    elif (( RAM_GB < 8 )); then
      TAK_SERVICE=takserver-noplugins SERVICE_REASON="only ${RAM_GB} GB RAM"
    else
      TAK_SERVICE=takserver SERVICE_REASON="${RAM_GB} GB RAM"
    fi
  else
    SERVICE_AUTO=0 SERVICE_REASON="set in config"
  fi

  if [[ $INSTALL_MODE == native ]]; then detect_existing_native; fi
}

# Installed takserver package as "5.8-92", or empty.
installed_release() {
  local v=''
  if [[ $PKG_TYPE == deb ]]; then
    if [[ $(dpkg-query -W -f='${Status}' takserver 2>/dev/null || true) == *' installed' ]]; then
      v=$(dpkg-query -W -f='${Version}' takserver)
    fi
  elif rpm -q takserver >/dev/null 2>&1; then
    v=$(rpm -q --qf '%{VERSION}-%{RELEASE}' takserver)
  fi
  printf '%s' "$v" | sed -E 's/-RELEASE-?/-/'
}

# Decide between a fresh install, keeping what's there, or upgrading it.
detect_existing_native() {
  EXISTING_RELEASE=$(installed_release)
  NEEDS_DB_UPGRADE=0
  if [[ -z $EXISTING_RELEASE ]]; then
    INSTALL_ACTION=fresh
  elif [[ $EXISTING_RELEASE == "$TAK_RELEASE" ]]; then
    INSTALL_ACTION=keep
  elif version_ge "$EXISTING_RELEASE" "$TAK_RELEASE"; then
    die "TAK Server $EXISTING_RELEASE is already installed, which is newer than $TAK_RELEASE.
Downgrading isn't supported. Pick $(version_mm "$EXISTING_RELEASE") or newer, or remove the installed package first."
  else
    INSTALL_ACTION=upgrade
    local from
    from=$(version_mm "$EXISTING_RELEASE")
    if [[ $(postgres_for "$from") != "$PG_VER" ]]; then NEEDS_DB_UPGRADE=1; fi
  fi
  log "Existing install: ${EXISTING_RELEASE:-none} -> action: $INSTALL_ACTION"
}

# Offer the other service as an option; the detected one is the default. Native installs only,
# and only when the config didn't pin TAK_SERVICE.
choose_service() {
  [[ $INSTALL_MODE == native && $SERVICE_AUTO == 1 && $ASSUME_YES != 1 ]] || return 0
  local default=1
  if [[ $TAK_SERVICE == takserver-noplugins ]]; then default=2; fi
  say "  TAK Server services ${C_DIM}(recommended for this machine: $TAK_SERVICE, $SERVICE_REASON)${C_RESET}"
  say "    1) takserver             full server, including the plugin service" \
      "    2) takserver-noplugins   messaging + API only, for a Pi or under 8 GB RAM"
  choose "Service" 2 "$default"
  local picked
  picked=$([[ $CHOICE == 1 ]] && echo takserver || echo takserver-noplugins)
  if [[ $picked != "$TAK_SERVICE" ]]; then
    TAK_SERVICE=$picked SERVICE_REASON="your choice"
    if [[ $picked == takserver ]] && { [[ $IS_PI == 1 ]] || (( RAM_GB < 8 )); }; then
      warn "The full server on this hardware may run short of memory. Re-run with option 2 if it's unstable."
    fi
  fi
}
