#!/usr/bin/env bash
#
# Retrobox installer.
#
# Usage:
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash
#   curl -fsSL https://retroboxproject.github.io/install.sh | bash -s -- [OPTIONS]
#
# Debian, Ubuntu and Fedora families get Retrobox's repository of apt or dnf,
# and so its updates with the ones of the system. Any other system
# (Arch, immutable distros, Bazzite...) builds from source by running the
# install.sh of retrobox-core.
#
# --labwc or --openbox also turn the machine into a Retrobox console with
# retrobox-console-settings (https://github.com/RetroboxProject/retrobox-console-settings)
# and retrobox-greeter (its login and lock screen, with LightDM): Debian and Ubuntu only.
#
# Environment variables:
#   RETROBOX_REF   Optional branch or tag of retrobox-core for source installs.

set -euo pipefail

readonly ORG="RetroboxProject"
readonly REPOSITORY="https://retroboxproject.github.io/apt"
# retrobox-core recommends the rest of the components
readonly -a PACKAGES=(retrobox-core retrostation retrobox-overlay)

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
                included (default: the latest stable release). The updates
                bring the pre-releases too.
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

# Print the suite of Retrobox's apt repository for this system.
apt_suite() {
  if [[ "${FAMILY}" == ubuntu ]]; then
    ubuntu_release "${UBUNTU_TARGET}" 2
  else
    echo "${DEBIAN_CODENAME:-${VERSION_CODENAME:-}}"
  fi
}

# Add one of Retrobox's apt repositories.
# Args: repository (releases|prereleases), suite, name of its .sources file.
add_apt_repository() {
  local key=/etc/apt/keyrings/retrobox.asc
  curl -fsSL --proto '=https' --tlsv1.2 -o "${TMP_DIR}/retrobox.asc" "${REPOSITORY}/$1/retrobox.asc"
  curl -fsSL --proto '=https' --tlsv1.2 -o /dev/null "${REPOSITORY}/$1/dists/$2/InRelease" ||
    die "there are no packages for ${PRETTY_NAME:-this system} (${2:-unknown}); try --source"
  "${SUDO[@]}" install -D -m 644 "${TMP_DIR}/retrobox.asc" "${key}"
  printf 'Types: deb\nURIs: %s\nSuites: %s\nArchitectures: %s\nComponents: main\nSigned-By: %s\n' \
    "${REPOSITORY}/$1" "$2" "$(dpkg --print-architecture)" "${key}" |
    "${SUDO[@]}" tee "/etc/apt/sources.list.d/$3" >/dev/null
  log "Added ${REPOSITORY}/$1 ($2)"
}

install_from_apt() {
  local suite
  local -a packages=("${PACKAGES[@]}")
  # The session brings retrobox-console-settings and retrobox-greeter: the login
  # and lock screen of LightDM, and so LightDM itself.
  [[ -z "${SESSION}" ]] || packages+=("retrobox-session-${SESSION}")
  setup_privileges
  suite="$(apt_suite)"
  add_apt_repository releases "${suite}" retrobox.sources
  ((PRERELEASE == 0)) || add_apt_repository prereleases "${suite}" retrobox-prereleases.sources
  log "Updating package lists"
  "${SUDO[@]}" apt-get update
  log "Installing packages and their dependencies"
  "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
  [[ "${SESSION}" != openbox ]] || write_openbox_polkit_rule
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

# Add one of Retrobox's dnf repositories.
# Args: name of its .repo file.
add_dnf_repository() {
  curl -fsSL --proto '=https' --tlsv1.2 -o "${TMP_DIR}/$1" "${REPOSITORY}/$1"
  "${SUDO[@]}" install -m 644 "${TMP_DIR}/$1" "/etc/yum.repos.d/$1"
  log "Added ${REPOSITORY}/$1"
}

install_from_dnf() {
  setup_privileges
  # libvlc, for retrostation, is in RPM Fusion
  if ! rpm --query --quiet rpmfusion-free-release; then
    log "Enabling RPM Fusion (free)"
    "${SUDO[@]}" dnf install -y \
      "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$(rpm --eval '%fedora').noarch.rpm"
  fi
  add_dnf_repository retrobox.repo
  ((PRERELEASE == 0)) || add_dnf_repository retrobox-prereleases.repo
  log "Installing packages and their dependencies"
  "${SUDO[@]}" dnf install -y "${PACKAGES[@]}"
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
      install_from_apt
      ;;
    debian) install_from_apt ;;
    fedora) install_from_dnf ;;
    source)
      ((FORCE_SOURCE)) ||
        log "No packages for this system (${ID:-unknown}, $(uname -m)); building from source"
      install_from_source
      ;;
  esac
  log "Retrobox installed. Start it with: retrobox"
}

main "$@"
