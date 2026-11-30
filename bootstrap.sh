#!/usr/bin/env bash
#
# homelab-bootstrap: prepare a fresh Ubuntu Server for remote administration
# over SSH + Tailscale (+ Ansible, driven from another repository).
#
# Safe to re-run. Does not touch firewall rules, SSH authentication settings,
# disks, or reboot the machine.
#
# Optional environment variables:
#   ALLOW_UNSUPPORTED=1   continue on an Ubuntu release other than 24.04 / 26.04

set -Eeuo pipefail

readonly SUPPORTED_VERSIONS=("24.04" "26.04")
readonly PACKAGES=(openssh-server python3 python3-apt git curl ca-certificates)
readonly TAILSCALE_INSTALL_URL="https://tailscale.com/install.sh"
readonly TAILSCALE_REPO_URL="https://pkgs.tailscale.com/stable/ubuntu"
readonly LOGIND_DROPIN="/etc/systemd/logind.conf.d/90-homelab-bootstrap.conf"
readonly SLEEP_DROPIN="/etc/systemd/sleep.conf.d/90-homelab-bootstrap.conf"

SUDO=()
TMP_DIR=""

log()  { printf '[INFO]  %s\n' "$*"; }
warn() { printf '[WARN]  %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

on_error() { printf '[ERROR] line %s: "%s" failed (exit %s)\n' "$1" "$2" "$3" >&2; }
cleanup()  { [[ -n "${TMP_DIR}" ]] && rm -rf "${TMP_DIR}"; return 0; }
trap 'on_error "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
trap cleanup EXIT

# --- Preflight --------------------------------------------------------------

check_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found: not a supported system."
  # shellcheck source=/dev/null
  . /etc/os-release
  [[ "${ID:-}" == "ubuntu" ]] || die "Ubuntu required (detected: ${ID:-unknown})."
  [[ -d /run/systemd/system ]] || die "systemd is required."

  local v supported=0
  for v in "${SUPPORTED_VERSIONS[@]}"; do
    [[ "${VERSION_ID:-}" == "${v}" ]] && supported=1
  done
  if ((supported)); then
    log "Ubuntu ${VERSION_ID} (${VERSION_CODENAME:-?}) detected."
  elif [[ "${ALLOW_UNSUPPORTED:-0}" == "1" ]]; then
    warn "Ubuntu ${VERSION_ID:-?} is not tested; continuing (ALLOW_UNSUPPORTED=1)."
  else
    die "Ubuntu ${VERSION_ID:-?} is not supported (expected: ${SUPPORTED_VERSIONS[*]}). Set ALLOW_UNSUPPORTED=1 to override."
  fi
}

check_privileges() {
  if [[ "${EUID}" -eq 0 ]]; then
    SUDO=()
    return
  fi
  command -v sudo >/dev/null 2>&1 || die "sudo is required when not running as root."
  sudo -v || die "This user cannot use sudo."
  SUDO=(sudo)
}

# Install stdin to $1 (mode 0644, root) only when the content differs.
# Returns 0 if the file changed, 1 if it was already up to date.
install_file() {
  local dest="$1" new
  new="$(mktemp -p "${TMP_DIR}")"
  cat >"${new}"
  if "${SUDO[@]}" test -f "${dest}" && "${SUDO[@]}" cmp -s "${new}" "${dest}"; then
    return 1
  fi
  "${SUDO[@]}" install -D -m 0644 -o root -g root "${new}" "${dest}"
}

# --- Steps ------------------------------------------------------------------

install_packages() {
  log "Updating APT metadata..."
  "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  log "Installing packages: ${PACKAGES[*]}"
  "${SUDO[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${PACKAGES[@]}"
}

enable_ssh() {
  log "Enabling OpenSSH server..."
  "${SUDO[@]}" systemctl enable --now ssh
}

install_tailscale() {
  if command -v tailscale >/dev/null 2>&1; then
    log "Tailscale already installed ($(tailscale version | head -n1))."
  else
    log "Checking that Tailscale publishes packages for Ubuntu ${VERSION_CODENAME:-?}..."
    curl -fsSI --max-time 20 "${TAILSCALE_REPO_URL}/${VERSION_CODENAME:-unknown}.noarmor.gpg" >/dev/null \
      || die "No Tailscale repository for Ubuntu '${VERSION_CODENAME:-unknown}' (or tailscale.com unreachable)."
    log "Installing Tailscale with the official installer (${TAILSCALE_INSTALL_URL})..."
    curl -fsSL "${TAILSCALE_INSTALL_URL}" -o "${TMP_DIR}/tailscale-install.sh"
    "${SUDO[@]}" sh "${TMP_DIR}/tailscale-install.sh"
  fi
  log "Enabling tailscaled at boot..."
  "${SUDO[@]}" systemctl enable --now tailscaled
}

authenticate_tailscale() {
  if tailscale ip -4 >/dev/null 2>&1; then
    log "Tailscale already authenticated."
    return
  fi
  log "Tailscale is not authenticated. Starting interactive login."
  log "Open the URL printed below in a browser, then sign in to your tailnet."
  if [[ ! -t 0 ]]; then
    warn "No interactive terminal detected; the URL is still printed below."
  fi
  "${SUDO[@]}" tailscale up
}

configure_power() {
  log "Disabling suspend/hibernation and ignoring lid closure..."
  local changed=0

  install_file "${SLEEP_DROPIN}" <<'EOF' && changed=1 || true
# Managed by homelab-bootstrap: this machine runs 24/7.
[Sleep]
AllowSuspend=no
AllowHibernation=no
AllowSuspendThenHibernate=no
AllowHybridSleep=no
EOF

  install_file "${LOGIND_DROPIN}" <<'EOF' && changed=1 || true
# Managed by homelab-bootstrap: keep running with the lid closed.
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

  if ((changed)); then
    # logind re-reads its configuration on SIGHUP; no restart needed.
    "${SUDO[@]}" systemctl kill --signal=HUP systemd-logind.service
    log "Power configuration updated."
  else
    log "Power configuration already up to date."
  fi

  # Critical-battery and thermal protection are deliberately left untouched
  # (kernel thermal throttling, firmware shutdown, UPower/thermald if present).
  local upower_conf=/etc/UPower/UPower.conf action
  if [[ -r "${upower_conf}" ]]; then
    action="$(sed -n 's/^CriticalPowerAction=//p' "${upower_conf}" | tail -n1)"
    case "${action}" in
      Hibernate|HybridSleep) warn "UPower CriticalPowerAction=${action} cannot work with hibernation disabled; consider PowerOff (not changed)." ;;
    esac
  fi
}

# --- Report -----------------------------------------------------------------

local_ip() {
  local ip=""
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1)" || true
  [[ -n "${ip}" ]] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')" || true
  printf '%s' "${ip:-unknown}"
}

verify_and_report() {
  local failures=0 user ts_ip ssh_target
  user="${SUDO_USER:-$(id -un)}"
  ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"

  if systemctl is-active --quiet ssh || systemctl is-active --quiet ssh.socket; then
    log "OK    SSH server is active."
  else
    warn "FAIL  SSH server is not active."; failures=$((failures + 1))
  fi

  if python3 --version >/dev/null 2>&1 && python3 -c 'import apt' >/dev/null 2>&1; then
    log "OK    $(python3 --version) with python3-apt."
  else
    warn "FAIL  python3 / python3-apt unusable."; failures=$((failures + 1))
  fi

  if systemctl is-active --quiet tailscaled && [[ -n "${ts_ip}" ]]; then
    log "OK    Tailscale is up."
  else
    warn "FAIL  Tailscale is not up (run: sudo tailscale up)."; failures=$((failures + 1))
  fi

  ssh_target="${ts_ip:-$(local_ip)}"
  printf '\n==================== Summary ====================\n'
  printf ' Hostname     : %s\n' "$(hostname)"
  printf ' User         : %s\n' "${user}"
  printf ' Local IP     : %s\n' "$(local_ip)"
  printf ' Tailscale IP : %s\n' "${ts_ip:-not connected}"
  printf ' SSH command  : ssh %s@%s\n' "${user}" "${ssh_target}"
  printf '=================================================\n'
  printf ' Authorize your SSH public key on this machine if not done yet:\n'
  printf '   ssh-copy-id %s@%s\n\n' "${user}" "${ssh_target}"

  ((failures == 0)) || die "${failures} check(s) failed."
  log "Bootstrap complete. No reboot required."
}

main() {
  TMP_DIR="$(mktemp -d)"
  check_os
  check_privileges
  install_packages
  enable_ssh
  install_tailscale
  authenticate_tailscale
  configure_power
  verify_and_report
}

main "$@"
