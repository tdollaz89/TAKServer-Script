#!/usr/bin/env bash
# Shared helpers: validation, and running commands "inside" TAK
# (as the tak user for a native install, or via docker exec for a container install).

require_root() {
  if [[ $EUID -ne 0 ]]; then die "Run as root: sudo $0 $*"; fi
}

# Values end up inside single-quoted shell assignments and XML attributes.
validate_text() {
  local name=$1 value=$2
  if [[ -z $value ]]; then die "$name must not be empty"; fi
  if [[ $value == *[\'\"\<\>\&\\]* ]]; then die "$name must not contain quotes, <, >, & or backslashes: $value"; fi
}

validate_username() {
  if [[ ! $1 =~ ^[A-Za-z0-9._-]+$ ]]; then die "Invalid username '$1' (letters, digits, . _ - only)"; fi
}

primary_ip() {
  { ip route get 1.1.1.1 2>/dev/null || true; } | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}'
}

# Run a command where /opt/tak is TAK's home: as the tak user (native) or in the container.
tak_exec() {
  if [[ $INSTALL_MODE == docker ]]; then
    docker exec "$TAK_CONTAINER" bash -c "$1"
  else
    sudo -u tak bash -c "$1"
  fi
}

# Same, but with root privileges (needed for UserManager.jar on native installs).
tak_exec_root() {
  if [[ $INSTALL_MODE == docker ]]; then
    docker exec "$TAK_CONTAINER" bash -c "$1"
  else
    bash -c "$1"
  fi
}

# set_shell_var FILE KEY VALUE — rewrite a KEY=... line in a shell file as KEY='VALUE'.
set_shell_var() {
  local file=$1 key=$2 esc
  esc=$(printf '%s' "$3" | sed -e 's/[|&]/\\&/g')
  if grep -qE "^${key}=" "$file"; then
    sed -i -E "s|^${key}=.*|${key}='${esc}'|" "$file"
  else
    printf "%s='%s'\n" "$key" "$3" >> "$file"
  fi
}
