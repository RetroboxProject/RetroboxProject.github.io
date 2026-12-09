#!/usr/bin/env bash
#
# Retrobox installer.
#
# Usage:
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash -s -- [OPTIONS]
#
# Debian, Ubuntu and Fedora families install the release packages of every
# Retrobox component; apt/dnf pull in all the dependencies. Any other system
# (Arch, immutable distros, Bazzite...) builds from source by running the
# install.sh of retrobox-core.
#
# --labwc or --openbox also turn the machine into a Retrobox console with
# retrobox-system-settings (https://github.com/RetroboxProject/retrobox-system-settings)
# and retrobox-greeter (its login and lock screen, with LightDM): Debian and Ubuntu only.
#
# Environment variables:
#   GITHUB_TOKEN   Optional token to avoid GitHub API rate limits.
#   RETROBOX_REF   Optional branch or tag of retrobox-core for source installs.

set -euo pipefail

readonly ORG="RetroboxProject"
readonly GITHUB_API="https://api.github.com"
readonly SETTINGS="retrobox-system-settings"

# Components, in install order; each one is published by ${ORG}/<component>.
readonly -a COMPONENTS=(
  retrobox-core
  retrobox-mangohud
  retrostation
  retrobox-overlay
)

# Release assets that must never be installed.
readonly EXCLUDE_RE='dbgsym|debuginfo|debugsource|\.src\.rpm$'
# Any distro marker in an asset name. Assets carrying one are only used when
# it matches the running system; assets without any are considered generic.
readonly ANY_TAG_RE='(debian|ubuntu|fedora)[-_.]?[0-9]|[._-]fc[0-9]+|[._-]el[0-9]+|deb[0-9]+[_.]|trixie|bookworm|bullseye|forky|focal|jammy|noble|resolute|oracular|plucky|questing'
# Names of the release assets holding SHA-256 checksums (lower case).
readonly CHECKSUM_RE='^sha256sums?(\.txt)?$'
# Ubuntu releases the installer knows: "version codename".
readonly -a UBUNTU_RELEASES=(
  "20.04 focal" "22.04 jammy" "24.04 noble" "24.10 oracular"
  "25.04 plucky" "25.10 questing" "26.04 resolute"
)

PRERELEASE=0
FORCE_SOURCE=0
SESSION=""
FAMILY=""
ARCH=""
UBUNTU_TARGET=""
TMP_DIR=""
SUDO=()
DOWNLOAD_URLS=()
# Checksum file URL of each entry in DOWNLOAD_URLS (empty when none exists).
CHECKSUM_URLS=()

log() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  [[ -z "${TMP_DIR}" ]] || rm -rf -- "${TMP_DIR}"
}

usage() {
  cat <<'EOF'
Retrobox installer

Options:
  --prerelease  Install the newest release of each component, pre-releases
                included (default: the latest stable release).
  --source      Build from source instead of installing packages.
  --labwc       Also install the console session for LightDM (labwc,
                Wayland), with retrobox-greeter as the login and the lock
                screen, no autologin (Debian and Ubuntu only).
  --openbox     The same with the Openbox session (X11).
  -h, --help    Show this help.
EOF
}

setup_privileges() {
  if [[ "${EUID}" -eq 0 ]]; then
    SUDO=()
    return
  fi
  command -v sudo >/dev/null 2>&1 ||
    die "root privileges are required: run as root or install sudo"
  SUDO=(sudo)
}

has_word() { [[ " $1 " == *" $2 "* ]]; }

load_os_release() {
  local file
  for file in /etc/os-release /usr/lib/os-release; do
    if [[ -r "${file}" ]]; then
      # shellcheck disable=SC1090
      . "${file}"
      return
    fi
  done
  warn "cannot read /etc/os-release"
}

# Print the distribution family: ubuntu, debian, fedora or other.
detect_family() {
  local id="${ID:-}" like="${ID_LIKE:-}"
  # Image-based systems (Silverblue, Bazzite...) cannot take plain packages.
  if [[ -e /run/ostree-booted ]]; then
    echo other
  elif [[ "${id}" == ubuntu ]] || has_word "${like}" ubuntu; then
    echo ubuntu
  elif [[ "${id}" == debian ]] || has_word "${like}" debian; then
    echo debian
  elif [[ "${id}" == fedora ]] || { has_word "${like}" fedora &&
    [[ ! "${id}" =~ ^(rhel|centos|almalinux|rocky|ol|amzn)$ ]]; }; then
    echo fedora
  else
    echo other
  fi
}

# Print the CPU family supported by the packages, or nothing.
detect_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo x86_64 ;;
    aarch64 | arm64) echo aarch64 ;;
    *) echo ;;
  esac
}

cpu_supports_x86_64_v3() {
  local flags flag
  flags="$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null)" || return 1
  flags="${flags//$'\t'/ }"
  for flag in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do
    [[ " ${flags} " == *" ${flag} "* ]] || return 1
  done
}

# Print the field (1: version, 2: codename) of the Ubuntu release whose
# version or codename is $1.
ubuntu_release() {
  local entry
  for entry in "${UBUNTU_RELEASES[@]}"; do
    if has_word "${entry}" "$1"; then
      cut -d' ' -f"$2" <<<"${entry}"
      return
    fi
  done
}

# Set UBUNTU_TARGET: the newest LTS not newer than the base release.
resolve_ubuntu_target() {
  local base year month
  if [[ "${ID:-}" == ubuntu ]]; then
    base="${VERSION_ID:-}"
  else
    base="$(ubuntu_release "${UBUNTU_CODENAME:-none}" 1)"
  fi
  [[ "${base}" =~ ^[0-9]+\.[0-9]+$ ]] ||
    die "cannot tell which Ubuntu release this is; try --source"
  year=$((10#${base%%.*}))
  month=$((10#${base#*.}))
  # LTS releases come out in April of even years.
  if ((year % 2 == 1)); then
    year=$((year - 1))
  elif ((month < 4)); then
    year=$((year - 2))
  fi
  UBUNTU_TARGET="$(printf '%02d.04' "${year}")"
  if [[ "${UBUNTU_TARGET}" != "${base}" ]]; then
    log "Ubuntu ${base} is not an LTS release; using Ubuntu ${UBUNTU_TARGET} packages"
  fi
}

# Print a regular expression matching the asset names built for this system.
distro_tag_regex() {
  local -a parts=()
  local version="" codename=""
  case "${FAMILY}" in
    ubuntu)
      parts+=("ubuntu[-_.]?${UBUNTU_TARGET//./\\.}" "ubuntu[-_.]?${UBUNTU_TARGET//./}")
      codename="$(ubuntu_release "${UBUNTU_TARGET}" 2)"
      ;;
    debian)
      [[ "${ID:-}" != debian ]] || version="${VERSION_ID:-}"
      codename="${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}"
      # Builds are tagged "debian13" or "deb13". Testing and sid have no
      # version number: any Debian build will do there (apt takes the newest).
      if [[ -n "${version}" ]]; then
        parts+=("debian[-_.]?${version}" "deb${version}[_.]")
      else
        parts+=('deb[0-9]+[_.]')
      fi
      ;;
    fedora)
      version="${VERSION_ID:-}"
      [[ ! "${version}" =~ ^[0-9]+$ ]] || parts+=("fc${version}" "fedora[-_.]?${version}")
      ;;
  esac
  [[ -z "${codename}" ]] || parts+=("${codename}")
  # With no marker for this system, a regex that never matches.
  ((${#parts[@]} > 0)) || parts=('a^')
  local IFS='|'
  printf '(%s)' "${parts[*]}"
}

# Print the asset-name regexes for a package type, best match first.
arch_regexes() {
  local v3=0
  cpu_supports_x86_64_v3 && v3=1
  case "$1:${ARCH}" in
    deb:x86_64)
      ((v3)) && echo '[_.-](amd64[_-]?v3|x86[_-]64[_-]v3)\.deb$'
      echo '[_.-]amd64\.deb$'
      ;;
    deb:aarch64) echo '[_.-]arm64\.deb$' ;;
    rpm:x86_64)
      ((v3)) && echo '\.x86[_-]64[_-]?v3\.rpm$'
      echo '\.x86_64\.rpm$'
      ;;
    rpm:aarch64) echo '\.aarch64\.rpm$' ;;
  esac
  # Architecture-independent packages, used when no CPU-specific one exists.
  case "$1" in
    deb) echo '[_.-]all\.deb$' ;;
    rpm) echo '\.noarch\.rpm$' ;;
  esac
}

api_get() {
  local -a headers=(-H "Accept: application/vnd.github+json")
  [[ -z "${GITHUB_TOKEN:-}" ]] || headers+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  curl -fsSL --proto '=https' --tlsv1.2 "${headers[@]}" "$1"
}

# Print the JSON of the release to install: the latest stable one, or with
# --prerelease the newest of any kind (the list is sorted newest first). A
# repository with no stable release yet falls back to its newest one.
fetch_release() {
  local url="${GITHUB_API}/repos/${ORG}/$1/releases"
  if ((PRERELEASE == 0)); then
    api_get "${url}/latest" 2>/dev/null && return
  fi
  api_get "${url}?per_page=1"
}

# Read asset URLs on stdin and print those to install.
# Args: package type (deb|rpm), distro tag regex, package name regex.
select_assets() {
  local ext="$1" tag_re="$2" name_re="$3"
  local url name arch_re
  local -a all=() tagged=() generic=()
  mapfile -t all
  while IFS= read -r arch_re; do
    tagged=()
    generic=()
    for url in "${all[@]}"; do
      name="${url##*/}"
      name="${name,,}"
      [[ "${name}" =~ ${arch_re} && "${name}" =~ ${name_re} &&
        ! "${name}" =~ ${EXCLUDE_RE} ]] || continue
      if [[ "${name}" =~ ${tag_re} ]]; then
        tagged+=("${url}")
      elif [[ ! "${name}" =~ ${ANY_TAG_RE} ]]; then
        generic+=("${url}")
      fi
    done
    if ((${#tagged[@]} > 0)); then
      printf '%s\n' "${tagged[@]}"
      return
    elif ((${#generic[@]} > 0)); then
      printf '%s\n' "${generic[@]}"
      return
    fi
  done < <(arch_regexes "${ext}")
}

# Queue the packages of a component's release for download.
# Args: package type, distro tag regex, component, package name regex.
collect_component() {
  local ext="$1" tag_re="$2" component="$3" name_re="${4:-.}"
  local json tag kind="" url name sums_url=""
  local -a urls=() chosen=()
  json="$(fetch_release "${component}")" ||
    die "cannot fetch the releases of ${ORG}/${component} (rate limited? set GITHUB_TOKEN)"
  tag="$(sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' <<<"${json}" | head -n1)"
  [[ -n "${tag}" ]] || die "${ORG}/${component} has no releases"
  grep -q '"prerelease": *true' <<<"${json}" && kind=" (pre-release)"
  mapfile -t urls < <(sed -n 's/.*"browser_download_url": *"\([^"]*\)".*/\1/p' <<<"${json}")
  for url in "${urls[@]}"; do
    name="${url##*/}"
    if [[ "${name,,}" =~ ${CHECKSUM_RE} ]]; then
      sums_url="${url}"
      break
    fi
  done
  mapfile -t chosen < <(printf '%s\n' "${urls[@]}" | select_assets "${ext}" "${tag_re}" "${name_re}")
  if ((${#chosen[@]} == 0)); then
    warn "assets found in ${ORG}/${component} ${tag}:"
    printf '  %s\n' "${urls[@]##*/}" >&2
    warn "looking for: .${ext}, CPU ${ARCH}, distro match ${tag_re}, name ${name_re}"
    die "no matching .${ext} package in the ${component} release"
  fi
  log "Found ${component} ${tag}${kind}"
  for url in "${chosen[@]}"; do
    DOWNLOAD_URLS+=("${url}")
    CHECKSUM_URLS+=("${sums_url}")
  done
}

# Check a downloaded file against a checksum file ("<sha256>  <name>" lines).
verify_checksum() {
  local file="$1" sums="$2" name expected actual
  name="${file##*/}"
  expected="$(awk -v f="${name}" '
    { gsub(/\r/, ""); n = $2; sub(/^\*/, "", n); sub(/^.*\//, "", n) }
    n == f { print tolower($1); exit }
  ' "${sums}")"
  [[ -n "${expected}" ]] || die "${name} is not listed in the release checksum file"
  actual="$(sha256sum "${file}")"
  actual="${actual%% *}"
  [[ "${actual}" == "${expected}" ]] ||
    die "checksum mismatch for ${name} (expected ${expected}, got ${actual})"
  log "Verified ${name}"
}

download_packages() {
  local i url name sums_url
  local -A sums_files=()
  # Let the unprivileged apt sandbox user read the files.
  chmod 755 "${TMP_DIR}"
  for i in "${!DOWNLOAD_URLS[@]}"; do
    url="${DOWNLOAD_URLS[i]}"
    name="${url##*/}"
    sums_url="${CHECKSUM_URLS[i]}"
    log "Downloading ${name}"
    curl -fsSL --proto '=https' --tlsv1.2 -o "${TMP_DIR}/${name}" "${url}"
    if [[ -z "${sums_url}" ]]; then
      warn "no checksum file in the release of ${name}; skipping verification"
      continue
    fi
    if [[ -z "${sums_files[${sums_url}]:-}" ]]; then
      sums_files[${sums_url}]="${TMP_DIR}/sums.${i}"
      curl -fsSL --proto '=https' --tlsv1.2 -o "${sums_files[${sums_url}]}" "${sums_url}"
    fi
    verify_checksum "${TMP_DIR}/${name}" "${sums_files[${sums_url}]}"
  done
  chmod 644 "${TMP_DIR}"/*
}

install_packages() {
  local ext="$1"
  local -a files=("${TMP_DIR}"/*."${ext}")
  case "${ext}" in
    deb)
      log "Updating package lists"
      "${SUDO[@]}" apt-get update
      log "Installing packages and their dependencies"
      "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${files[@]}"
      ;;
    rpm)
      log "Installing packages and their dependencies"
      "${SUDO[@]}" dnf install -y "${files[@]}"
      ;;
  esac
}

# The Openbox session leaves the polkit rule to the machine: write it for the
# user running the installer, unless one is already there.
write_openbox_polkit_rule() {
  local rule=/etc/polkit-1/rules.d/50-retrobox-console.rules
  local user="${SUDO_USER:-}"
  ((EUID == 0)) || user="$(id -un)"
  if [[ -z "${user}" || "${user}" == root ]]; then
    log "Write the polkit rule for the user who plays: retrobox-polkit-rule USER | sudo tee ${rule}"
  elif "${SUDO[@]}" test -e "${rule}"; then
    log "Keeping the existing ${rule}"
  else
    log "Writing ${rule} for ${user}"
    "${SUDO[@]}" mkdir -p "${rule%/*}"
    retrobox-polkit-rule "${user}" | "${SUDO[@]}" tee "${rule}" >/dev/null
  fi
  log "LightDM now shows retrobox-greeter (the same button three times to log in; no autologin) and starts retrobox-openbox; it is also the lock screen (suspend, Win+L). Reboot to apply it."
}

install_from_packages() {
  local ext="$1" manager="$2" tag_re component
  command -v "${manager}" >/dev/null 2>&1 || die "${manager} not found"
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"
  setup_privileges
  tag_re="$(distro_tag_regex)"
  for component in "${COMPONENTS[@]}"; do
    collect_component "${ext}" "${tag_re}" "${component}"
  done
  # retrobox-system-settings ships .deb packages only.
  if [[ -n "${SESSION}" && "${ext}" == deb ]]; then
    collect_component deb "${tag_re}" "${SETTINGS}" \
      "^(${SETTINGS}|retrobox-session-${SESSION})_"
    # the sessions depend on it (it is not in the distribution): the login and lock
    # screen of LightDM, and so LightDM itself, which apt pulls in
    collect_component deb "${tag_re}" retrobox-greeter "^retrobox-greeter_"
  fi
  download_packages
  install_packages "${ext}"
  case "${SESSION}:${ext}" in
    openbox:deb) write_openbox_polkit_rule ;;
  esac
}

install_from_source() {
  command -v git >/dev/null 2>&1 || die "git is required for a source install"
  setup_privileges
  ((PRERELEASE == 0)) || warn "--prerelease does not apply to source installs; building ${RETROBOX_REF:-the default branch}"
  local -a clone=(git clone --depth 1)
  [[ -z "${RETROBOX_REF:-}" ]] || clone+=(--branch "${RETROBOX_REF}")
  log "Cloning ${ORG}/retrobox-core"
  "${clone[@]}" "https://github.com/${ORG}/retrobox-core.git" "${TMP_DIR}/retrobox-core"
  [[ -f "${TMP_DIR}/retrobox-core/install.sh" ]] || die "install.sh not found in retrobox-core"
  log "Running install.sh from retrobox-core"
  (cd "${TMP_DIR}/retrobox-core" && "${SUDO[@]}" bash ./install.sh)
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      --prerelease) PRERELEASE=1 ;;
      --source) FORCE_SOURCE=1 ;;
      --labwc | --openbox)
        [[ -z "${SESSION}" || "${SESSION}" == "${1#--}" ]] ||
          die "--labwc and --openbox cannot be used together"
        SESSION="${1#--}"
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
  done
}

main() {
  trap cleanup EXIT
  parse_args "$@"

  load_os_release
  FAMILY="$(detect_family)"
  ARCH="$(detect_arch)"
  if ((FORCE_SOURCE)) || [[ "${FAMILY}" == other || -z "${ARCH}" ]]; then
    FAMILY=source
  fi

  # Check every requirement of the session before installing anything.
  case "${SESSION}:${FAMILY}" in
    :* | openbox:debian | openbox:ubuntu | labwc:debian | labwc:ubuntu) ;;
    openbox:* | labwc:*) die "the ${SESSION} session is only packaged for Debian and Ubuntu" ;;
  esac

  TMP_DIR="$(mktemp -d)"
  case "${FAMILY}" in
    ubuntu)
      resolve_ubuntu_target
      install_from_packages deb apt-get
      ;;
    debian) install_from_packages deb apt-get ;;
    fedora) install_from_packages rpm dnf ;;
    source)
      ((FORCE_SOURCE)) ||
        log "No packages for this system (${ID:-unknown}, $(uname -m)); building from source"
      install_from_source
      ;;
  esac
  log "Retrobox installed. Start it with: retrobox"
}

main "$@"
