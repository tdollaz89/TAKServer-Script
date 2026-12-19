#!/usr/bin/env bash
# Pick the TAK Server version, then the installer for it, from the installers/ folder.
#
# Recognized files (from tak.gov):
#   takserver_<ver>-RELEASE<n>_all.deb       native install on Ubuntu / Raspberry Pi OS
#   takserver-<ver>-RELEASE-<n>.noarch.rpm   native install on Rocky / RHEL
#   takserver-docker-<ver>-RELEASE-<n>.zip   Docker install on any supported OS

# File name -> "5.9-24"
installer_version() {
  basename "$1" | grep -oE '[0-9]+(\.[0-9]+)+-RELEASE-?[0-9]+' | sed -E 's/-RELEASE-?/-/' | head -1 || true
}

installer_mode() {
  case $(basename "$1") in
    *.zip) echo docker ;;
    *)     echo native ;;
  esac
}

installer_kind() {
  case $(basename "$1") in
    *.zip) echo docker ;;
    *.deb) echo .deb ;;
    *.rpm) echo .rpm ;;
  esac
}

# list_installers [VERSION] — "release<TAB>path" for installers that fit this machine,
# newest first, native before docker. Optionally only those for one version (e.g. 5.9).
list_installers() {
  local want=${1:-} f name rel
  shopt -s nullglob
  for f in "$INSTALLER_DIR"/takserver*; do
    name=$(basename "$f")
    case $name in
      takserver_[0-9]*_all.deb)        if [[ $PKG_TYPE != deb ]]; then continue; fi ;;
      takserver-[0-9]*.noarch.rpm)     if [[ $PKG_TYPE != rpm ]]; then continue; fi ;;
      takserver-docker-[0-9]*.zip)     ;;
      *) continue ;;  # core/database/fed-hub/hardened bundles are not handled
    esac
    if [[ $INSTALL_MODE != auto && $(installer_mode "$f") != "$INSTALL_MODE" ]]; then continue; fi
    rel=$(installer_version "$f")
    if [[ -z $rel ]]; then continue; fi
    if [[ -n $want && $(version_mm "$rel") != "$want" ]]; then continue; fi
    # Middle column ranks native above docker when versions tie; dropped by cut.
    printf '%s\t%s\t%s\n' "$rel" "$([[ $name == *.zip ]] && echo 2 || echo 1)" "$f"
  done | sort -t $'\t' -k1,1Vr -k2,2n | cut -f1,3
  shopt -u nullglob
}

# Kinds of installer on hand for a version, e.g. ".deb, docker".
kinds_for() {
  local line kinds=()
  while IFS= read -r line; do
    [[ -n $line ]] && kinds+=("$(installer_kind "${line#*$'\t'}")")
  done < <(list_installers "$1")
  local IFS=,
  printf '%s' "${kinds[*]}" | sed 's/,/, /g'
}

download_hint() {
  local pkg
  if [[ $PKG_TYPE == deb ]]; then pkg="takserver_$1-RELEASExx_all.deb"; else pkg="takserver-$1-RELEASE-xx.noarch.rpm"; fi
  echo "Download $pkg (or takserver-docker-$1-RELEASE-xx.zip) from tak.gov into $INSTALLER_DIR/"
}

# Step 1: which TAK Server version. Sets TAK_VERSION (e.g. 5.9).
choose_version() {
  # A specific installer file decides the version.
  if [[ -n $INSTALLER ]]; then
    [[ -f $INSTALLER ]] || die "Installer not found: $INSTALLER"
    local from_file
    from_file=$(version_mm "$(installer_version "$INSTALLER")")
    [[ -n $from_file ]] || die "Can't tell the TAK Server version from '$(basename "$INSTALLER")'. Keep the file name tak.gov gave it."
    if [[ -n $TAK_VERSION && $TAK_VERSION != "$from_file" ]]; then
      die "TAK_VERSION is $TAK_VERSION but $(basename "$INSTALLER") is TAK Server $from_file."
    fi
    TAK_VERSION=$from_file
    return 0
  fi

  local versions=() kinds=() v i default=0 line
  mapfile -t versions < <({
    printf '%s\n' $KNOWN_VERSIONS
    list_installers | while IFS= read -r line; do version_mm "${line%%$'\t'*}"; done
    if [[ -n $TAK_VERSION ]]; then echo "$TAK_VERSION"; fi
  } | sort -Vru)
  for i in "${!versions[@]}"; do
    kinds[i]=$(kinds_for "${versions[i]}")
    if (( default == 0 )) && [[ -n ${kinds[i]} ]]; then default=$((i + 1)); fi
  done

  # Set in the config file.
  if [[ -n $TAK_VERSION ]]; then
    [[ -n $(kinds_for "$TAK_VERSION") ]] || die "No TAK Server $TAK_VERSION installer for this machine in $INSTALLER_DIR.
$(download_hint "$TAK_VERSION")"
    return 0
  fi

  if (( default == 0 )); then
    die "No TAK Server installers for $OS_NAME in $INSTALLER_DIR.
$(download_hint "${versions[0]}")"
  fi

  if [[ $ASSUME_YES == 1 ]]; then
    TAK_VERSION=${versions[default - 1]}
    return 0
  fi

  section "Which TAK Server version are you installing?"
  for i in "${!versions[@]}"; do
    v=${versions[i]}
    if [[ -n ${kinds[i]} ]]; then
      printf '    %d) %-5s %sJava %s %s PostgreSQL %s%s   installer: %s\n' $((i + 1)) "$v" "$C_DIM" \
        "$(java_for "$v")" "$G_SEP" "$(postgres_for "$v")" "$C_RESET" "${kinds[i]}" >&3
    else
      printf '    %s%d) %-5s Java %s %s PostgreSQL %s   no installer in installers/%s\n' "$C_DIM" $((i + 1)) "$v" \
        "$(java_for "$v")" "$G_SEP" "$(postgres_for "$v")" "$C_RESET" >&3
    fi
  done
  while true; do
    choose "Version" "${#versions[@]}" "$default"
    if [[ -n ${kinds[CHOICE - 1]} ]]; then break; fi
    printf '  %s%s%s\n' "$C_YELLOW" "$(download_hint "${versions[CHOICE - 1]}")" "$C_RESET" >&3
  done
  TAK_VERSION=${versions[CHOICE - 1]}
}

# Step 2: which installer for that version. Sets INSTALLER, INSTALL_MODE, TAK_RELEASE.
select_installer() {
  if [[ -z $INSTALLER ]]; then
    local lines=() line i
    mapfile -t lines < <(list_installers "$TAK_VERSION")
    (( ${#lines[@]} )) || die "No TAK Server $TAK_VERSION installer for this machine. $(download_hint "$TAK_VERSION")"

    CHOICE=1
    if (( ${#lines[@]} > 1 )) && [[ $ASSUME_YES != 1 ]]; then
      section "More than one $TAK_VERSION installer — which one?"
      for i in "${!lines[@]}"; do
        line=${lines[$i]}
        printf '    %d) %-7s %s%s\n' $((i + 1)) "$(installer_mode "${line#*$'\t'}")" \
          "$(basename "${line#*$'\t'}")" "$([[ $i == 0 ]] && echo "   ${C_DIM}(recommended)${C_RESET}")" >&3
      done
      choose "Installer" "${#lines[@]}" 1
    fi
    INSTALLER=${lines[$((CHOICE - 1))]#*$'\t'}
  fi

  INSTALLER=$(cd "$(dirname "$INSTALLER")" && pwd)/$(basename "$INSTALLER")
  INSTALL_MODE=$(installer_mode "$INSTALLER")
  TAK_RELEASE=$(installer_version "$INSTALLER")
  version_profile
  verify_installer "$INSTALLER"
}

# Catch truncated copies and saved login/error pages before touching the system.
verify_installer() {
  local f=$1 size_mb valid=1
  size_mb=$(( $(stat -c %s "$f") / 1024 / 1024 ))
  case $f in
    *.deb) dpkg-deb --info "$f" >/dev/null 2>&1 || valid=0 ;;
    *.rpm) rpm -qp "$f" >/dev/null 2>&1 || valid=0 ;;
    *.zip) if command -v unzip >/dev/null; then unzip -tq "$f" >/dev/null 2>&1 || valid=0; fi ;;
  esac
  if [[ $valid == 0 ]]; then
    die "$(basename "$f") is not a valid package (${size_mb} MB, $( (file -b "$f" 2>/dev/null || echo 'unknown type') | cut -c1-60)).
It is probably an incomplete download/copy, or a tak.gov login page saved under that name.
Compare checksums with: sha256sum \"$f\"   (shasum -a 256 on macOS, Get-FileHash in Windows PowerShell), then re-download or re-copy."
  fi
  log "Installer $(basename "$f") checks out (${size_mb} MB, sha256 $(sha256sum "$f" | cut -c1-16)…)"
}
