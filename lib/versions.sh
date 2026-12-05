#!/usr/bin/env bash
# What changes between TAK Server releases, from the 5.7, 5.8 and 5.9 Configuration Guides.
#
#             Java   PostgreSQL   Docker DB volume           Extra
#   5.7       17     15           /var/lib/postgresql/data
#   5.8       17     18           /var/lib/postgresql/data   upgrading from 5.7 needs upgrade-db.sh
#   5.9       25     18           /var/lib/postgresql        QUIC input on 8090/udp; EL8 gets Java 25 from Temurin
#
# Supported OS:
#   5.7, 5.8  Rocky/RHEL 8-9, Ubuntu 22.04, Raspberry Pi OS 64-bit
#   5.9       Rocky/RHEL 8-9, Ubuntu 22.04/24.04, Raspberry Pi OS 64-bit based on Debian 13+

KNOWN_VERSIONS="5.9 5.8 5.7"

# "5.9-24" / "5.9-RELEASE24" -> "5.9"
version_mm() { grep -oE '^[0-9]+\.[0-9]+' <<<"$1" | head -1 || true; }

# version_ge A B — true if A >= B (handles 5.10 > 5.9).
version_ge() { [[ $(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1) == "$2" ]]; }

java_for()     { if version_ge "$1" 5.9; then echo 25; else echo 17; fi; }
postgres_for() { if version_ge "$1" 5.8; then echo 18; else echo 15; fi; }

# Set everything that depends on TAK_VERSION.
version_profile() {
  JAVA_VER=$(java_for "$TAK_VERSION")
  PG_VER=$(postgres_for "$TAK_VERSION")
  QUIC_PORT=''
  DOCKER_DB_MOUNT=/var/lib/postgresql/data
  if version_ge "$TAK_VERSION" 5.9; then
    QUIC_PORT=8090
    DOCKER_DB_MOUNT=/var/lib/postgresql
  fi
  # Keep each version's database in its own folder: Postgres data can't be shared across
  # major versions, and 5.9 lays the volume out differently from 5.8.
  DOCKER_DB_DIR=${DOCKER_DB_DIR:-$DOCKER_BASE_DIR/db-data-$TAK_VERSION}

  local newest=${KNOWN_VERSIONS%% *} oldest=${KNOWN_VERSIONS##* }
  if ! version_ge "$newest" "$TAK_VERSION"; then
    warn "TAK Server $TAK_VERSION is newer than this script knows about ($newest). Using the $newest requirements (Java $JAVA_VER, PostgreSQL $PG_VER) — check its Configuration Guide for changes."
  elif ! version_ge "$TAK_VERSION" "$oldest"; then
    warn "TAK Server $TAK_VERSION is older than this script was written for ($oldest+). Expect differences."
  fi
}

supported_os_text() {
  if version_ge "$1" 5.9; then
    echo "Rocky/RHEL 8-9, Ubuntu 22.04/24.04, 64-bit Raspberry Pi OS on Debian 13+"
  else
    echo "Rocky/RHEL 8-9, Ubuntu 22.04, 64-bit Raspberry Pi OS"
  fi
}

os_supported_for() {
  local v=$1
  case "$OS_ID:$OS_MAJOR" in
    rocky:8|rocky:9|rhel:8|rhel:9|ubuntu:22) return 0 ;;
    ubuntu:24) version_ge "$v" 5.9 ;;
    debian:*|raspbian:*)
      [[ $IS_PI == 1 && $ARCH == aarch64 ]] || return 1
      if version_ge "$v" 5.9; then (( OS_MAJOR >= 13 )); fi ;;
    *) return 1 ;;
  esac
}
