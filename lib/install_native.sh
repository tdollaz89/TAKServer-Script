#!/usr/bin/env bash
# Native (.deb / .rpm) install, following section 4.2 of the TAK Server Configuration Guide.
# Version differences (Java 17 vs 25, PostgreSQL 15 vs 18) come from lib/versions.sh.

raise_file_limits() {
  if grep -qE '^\*\s+hard\s+nofile\s+32768' /etc/security/limits.conf; then
    ok "File limits already raised"
    return 0
  fi
  printf '* soft nofile 32768\n* hard nofile 32768\n' >> /etc/security/limits.conf
  ok "Raised open-file limit to 32768"
}

prereqs_debian() {
  export DEBIAN_FRONTEND=noninteractive
  task "Updating package lists"
  apt-get update -y
  task "Installing base packages"
  apt-get install -y lsb-release curl ca-certificates gnupg zip unzip openssl
  task "Adding the PostgreSQL apt repository"
  install -d /etc/apt/keyrings
  curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc -o /etc/apt/keyrings/postgresql.asc
  echo "deb [signed-by=/etc/apt/keyrings/postgresql.asc] https://apt.postgresql.org/pub/repos/apt/ $(lsb_release -cs)-pgdg main" \
    > /etc/apt/sources.list.d/postgresql.list
  apt-get update -y
  # Java comes in as a dependency of the takserver package.
}

prereqs_rhel() {
  task "Adding EPEL"
  dnf -y install dnf-plugins-core
  if [[ $OS_ID == rhel ]]; then
    dnf -y install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-${OS_MAJOR}.noarch.rpm"
  else
    dnf -y install epel-release
  fi
  task "Adding the PostgreSQL repository"
  if ! rpm -q pgdg-redhat-repo >/dev/null 2>&1; then
    dnf -y install "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${OS_MAJOR}-${ARCH}/pgdg-redhat-repo-latest.noarch.rpm"
  fi
  dnf -qy module disable postgresql
  task "Updating system packages (can take a while)"
  dnf -y update

  # PostGIS dependencies live in CRB (EL9) / PowerTools (EL8).
  task "Enabling CodeReady Builder / PowerTools"
  if [[ $OS_ID == rhel ]]; then
    subscription-manager config --rhsm.manage_repos=1 || true
    if ! subscription-manager repos --enable "codeready-builder-for-rhel-${OS_MAJOR}-${ARCH}-rpms"; then
      log "Could not enable CodeReady Builder via subscription-manager; trying the AWS RHUI repo name"
      dnf config-manager --set-enabled "codeready-builder-for-rhel-${OS_MAJOR}-rhui-rpms" \
        || die "Could not enable the CodeReady Builder repo (is this system registered?). Enable it manually, then re-run."
    fi
  elif [[ $OS_MAJOR == 8 ]]; then
    dnf config-manager --set-enabled powertools
  else
    dnf config-manager --set-enabled crb
  fi

  task "Installing Java $JAVA_VER"
  if [[ $JAVA_VER == 25 && $OS_MAJOR == 8 ]]; then
    # EL8 repos don't carry Java 25; the guide installs it from Eclipse Temurin.
    local distro=rhel
    if [[ $OS_ID == rocky ]]; then distro=rocky; fi
    cat > /etc/yum.repos.d/adoptium.repo <<EOF
[Adoptium]
name=Adoptium
baseurl=https://packages.adoptium.net/artifactory/rpm/$distro/8/\$basearch
enabled=1
gpgcheck=1
gpgkey=https://packages.adoptium.net/artifactory/api/gpg/key/public
EOF
    dnf -y install temurin-25-jdk
  else
    dnf -y install "java-${JAVA_VER}-openjdk-devel"
  fi
  dnf -y install checkpolicy zip unzip openssl
}

prepare_native() {
  task "Raising open-file limits"
  raise_file_limits
  "prereqs_$OS_FAMILY"
}

install_takserver_package() {
  case $INSTALL_ACTION in
    keep)
      ok "takserver $EXISTING_RELEASE is already installed — keeping it (certs/config steps still run)"
      return 0 ;;
    upgrade) task "Upgrading TAK Server $EXISTING_RELEASE → $TAK_RELEASE" ;;
    *)       task "Installing the TAK Server $TAK_RELEASE package (includes PostgreSQL $PG_VER)" ;;
  esac
  if [[ $PKG_TYPE == deb ]]; then
    apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$INSTALLER"
  else
    dnf -y install "$INSTALLER" --setopt=clean_requirements_on_remove=false
  fi
  ok "TAK Server package installed"
}

# Moving from PostgreSQL 15 (TAK < 5.8) to 18 needs TAK's migration script, which asks questions.
upgrade_database() {
  [[ $NEEDS_DB_UPGRADE == 1 ]] || return 0
  local script=$TAK_DIR/db-utils/upgrade-db.sh
  [[ -x $script ]] || die "Upgrade needs $script but it is missing."
  if [[ $ASSUME_YES == 1 || ! -t 5 ]]; then
    die "The database must be migrated from PostgreSQL $(postgres_for "$(version_mm "$EXISTING_RELEASE")") to $PG_VER, which is interactive.
Run:  sudo $script   then re-run this script."
  fi
  task "Migrating the database to PostgreSQL $PG_VER"
  progress_hold
  printf '\n  %sThe database needs migrating from PostgreSQL 15 to %s. Follow the prompts below.%s\n\n' "$C_BOLD" "$PG_VER" "$C_RESET" >&3
  "$script" <&5 >&3 2>&3 || die "Database migration ($script) failed. Fix the problem above, then re-run."
  printf '\n' >&3
  progress_release
  ok "Database migrated to PostgreSQL $PG_VER"
}

# Make sure `java` is the version this TAK release needs (an older one may still be the default).
ensure_java() {
  task "Checking Java $JAVA_VER is the default"
  if java -version 2>&1 | grep -q "version \"${JAVA_VER}[.\"]"; then
    ok "Java $JAVA_VER is the default"
    return 0
  fi
  local j found='' alt
  for j in /usr/lib/jvm/*/bin/java; do
    if "$j" -version 2>&1 | grep -q "version \"${JAVA_VER}[.\"]"; then found=$j; break; fi
  done
  [[ -n $found ]] || die "Java $JAVA_VER is not installed (looked under /usr/lib/jvm). TAK Server $TAK_VERSION needs it."
  alt=$(command -v alternatives || command -v update-alternatives)
  if ! "$alt" --set java "$found"; then
    "$alt" --install /usr/bin/java java "$found" 2500
    "$alt" --set java "$found"
  fi
  ok "Switched default Java to $found"
}

apply_selinux_policy() {
  if [[ $PKG_TYPE != rpm ]] || ! command -v selinuxenabled >/dev/null || ! selinuxenabled; then return 0; fi
  task "Applying the SELinux policy"
  if semodule -l | grep -q takserver; then
    ok "SELinux takserver policy already loaded"
    return 0
  fi
  (cd "$TAK_DIR" && ./apply-selinux.sh)
  semodule -l | grep -q takserver || die "SELinux takserver policy did not load"
  ok "SELinux takserver policy applied"
}

install_native() {
  TAK_DIR=/opt/tak
  install_takserver_package
  upgrade_database
  ensure_java
  apply_selinux_policy
  systemctl daemon-reload

  if ! systemctl cat "$TAK_SERVICE" >/dev/null 2>&1; then
    warn "Service $TAK_SERVICE not found; using takserver"
    TAK_SERVICE=takserver
  fi
}

restart_native() {
  task "Starting $TAK_SERVICE"
  systemctl enable "$TAK_SERVICE"
  systemctl restart "$TAK_SERVICE"
}
