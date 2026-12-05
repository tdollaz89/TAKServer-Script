#!/usr/bin/env bash
# Docker install from takserver-docker-<ver>.zip, following section 6.2 of the Configuration Guide.
# Version differences (database volume path, QUIC port) come from lib/versions.sh.

prepare_docker() {
  if [[ $OS_FAMILY == debian ]]; then
    export DEBIAN_FRONTEND=noninteractive
    task "Updating package lists"
    apt-get update -y
    task "Installing Docker"
    apt-get install -y zip unzip openssl curl
    if ! command -v docker >/dev/null; then apt-get install -y docker.io; fi
  else
    task "Installing Docker"
    dnf -y install dnf-plugins-core zip unzip openssl
    if ! command -v docker >/dev/null || docker --version 2>&1 | grep -qi podman; then
      # RHEL/Rocky ship podman, which conflicts with docker-ce.
      dnf -y remove podman buildah runc || true
      dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
      dnf -y install docker-ce docker-ce-cli containerd.io
    fi
  fi
  systemctl enable --now docker
  ok "Docker is running ($(docker --version))"
}

container_exists() {
  docker ps -a --format '{{.Names}}' | grep -qx "$1"
}

# Containers from another TAK version hold the same ports, so the new ones can't start.
stop_other_versions() {
  local others
  others=$(docker ps --format '{{.Names}}' | grep -E '^takserver(-db)?-' | grep -vxE "takserver(-db)?-$1" || true)
  [[ -n $others ]] || return 0
  warn "Other TAK Server containers are running: ${others//$'\n'/ }"
  confirm "Stop them so TAK Server $1 can use the ports?" \
    || die "Stop the other TAK Server containers first (docker stop ...), then re-run."
  task "Stopping old TAK Server containers"
  # shellcheck disable=SC2086
  docker stop $others
  # shellcheck disable=SC2086
  docker update --restart no $others
}

# Postgres data from another major version can't be reused.
check_db_dir() {
  local f found
  while IFS= read -r f; do
    found=$(tr -d '[:space:]' < "$f")
    if [[ $found != "$PG_VER" ]]; then
      die "$DOCKER_DB_DIR holds a PostgreSQL $found database, but TAK Server $TAK_VERSION uses PostgreSQL $PG_VER.
Point DOCKER_DB_DIR at a new folder (or remove the old one if you don't need that data)."
    fi
  done < <(find "$DOCKER_DB_DIR" -maxdepth 3 -name PG_VERSION 2>/dev/null)
}

install_docker() {
  local unpack_dir
  unpack_dir="$DOCKER_BASE_DIR/$(basename "$INSTALLER" .zip)"
  if [[ ! -d $unpack_dir ]]; then
    task "Unpacking $(basename "$INSTALLER")"
    mkdir -p "$unpack_dir"
    unzip -q "$INSTALLER" -d "$unpack_dir"
  fi
  DOCKER_DIR=$(dirname "$(dirname "$(find "$unpack_dir" -maxdepth 3 -path '*/tak/version.txt' | head -1)")")
  [[ -f $DOCKER_DIR/tak/version.txt ]] || die "Could not find tak/version.txt inside $(basename "$INSTALLER")"
  TAK_DIR=$DOCKER_DIR/tak

  local ver db_name net
  ver=$(tr -d '[:space:]' < "$TAK_DIR/version.txt")
  TAK_CONTAINER=takserver-$ver
  db_name=takserver-db-$ver
  net=takserver-$ver
  stop_other_versions "$ver"

  # Database password goes into CoreConfig before the images are built.
  local db_pass
  db_pass=$(openssl rand -hex 16)
  if grep -q 'password=""' "$TAK_DIR/CoreConfig.example.xml"; then
    sed -i -E "s#(<connection [^>]*password=\")\"#\1${db_pass}\"#" "$TAK_DIR/CoreConfig.example.xml"
    ok "Set database password in CoreConfig.example.xml"
  fi

  cd "$DOCKER_DIR"
  task "Building the database image (PostgreSQL $PG_VER)"
  docker build -t "takserver-db:$ver" -f docker/Dockerfile.takserver-db .
  task "Building the TAK Server image (a few minutes)"
  docker build -t "takserver:$ver" -f docker/Dockerfile.takserver .

  if ! docker network inspect "$net" >/dev/null 2>&1; then docker network create "$net"; fi

  mkdir -p "$DOCKER_DB_DIR"
  check_db_dir
  if ! container_exists "$db_name"; then
    task "Starting the database container"
    # Postgres is only reachable on the docker network — not published on the host.
    docker run -dt --restart unless-stopped \
      -v "$DOCKER_DB_DIR":"$DOCKER_DB_MOUNT":z \
      -v "$TAK_DIR":/opt/tak:z \
      --network "$net" --network-alias tak-database \
      --name "$db_name" "takserver-db:$ver"
  fi

  if ! container_exists "$TAK_CONTAINER"; then
    task "Starting the TAK Server container"
    local port_args=() p
    for p in $DOCKER_PORTS; do port_args+=(-p "$p:$p"); done
    if [[ -n $QUIC_PORT ]]; then port_args+=(-p "$QUIC_PORT:$QUIC_PORT/udp"); fi
    docker run -dt --restart unless-stopped \
      -v "$TAK_DIR":/opt/tak:z \
      "${port_args[@]}" \
      --network "$net" --name "$TAK_CONTAINER" "takserver:$ver"
  fi
  cd - >/dev/null
  ok "Containers running: $db_name, $TAK_CONTAINER"
}

restart_docker() {
  task "Starting TAK Server in the container"
  docker exec -d "$TAK_CONTAINER" bash -c "cd /opt/tak/ && ./configureInDocker.sh"
}
