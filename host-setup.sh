#!/usr/bin/env bash
# Host prerequisites for qlean Windows guests (Linux x86_64 + KVM only).
#
#   host-setup.sh          # check only, no root required
#   host-setup.sh --fix    # install packages and apply root-owned config (sudo)
#
# Idempotent: safe to re-run. Re-run the check mode after --fix.
set -euo pipefail

MODE="check"
[[ "${1:-}" == "--fix" ]] && MODE="fix"

PKGS_ARCH=(qemu-full libvirt edk2-ovmf swtpm xorriso)
PKGS_DEBIAN=(qemu-system-x86 ovmf swtpm xorriso libvirt-clients)
OVMF_PAIRS=(
  "/usr/share/edk2/x64/OVMF_CODE.4m.fd:/usr/share/edk2/x64/OVMF_VARS.4m.fd"
  "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd"
)
HELPER="/usr/lib/qemu/qemu-bridge-helper"
BRIDGE_CONF="/etc/qemu/bridge.conf"

gaps=0
ok()   { printf 'ok       %s\n' "$1"; }
miss() { printf 'MISSING  %s: %s\n' "$1" "$2"; gaps=$((gaps + 1)); }

detect_distro() {
  if command -v pacman >/dev/null 2>&1; then echo arch
  elif command -v apt-get >/dev/null 2>&1; then echo debian
  else echo unknown; fi
}

if [[ "$MODE" == "fix" ]]; then
  if [[ $EUID -ne 0 ]]; then
    echo "host-setup.sh --fix must run as root (try: sudo $0 --fix)" >&2
    exit 1
  fi
  case "$(detect_distro)" in
    arch)    pacman -S --needed --noconfirm "${PKGS_ARCH[@]}" ;;
    debian)  apt-get update && apt-get install -y "${PKGS_DEBIAN[@]}" ;;
    *) echo "unsupported distribution: install qemu, libvirt, OVMF, swtpm and xorriso manually" >&2; exit 1 ;;
  esac
  # Windows 11 requires TPM 2.0 and Secure Boot; make sure libvirt is up so the
  # `qlean` NAT network can be defined on first use.
  systemctl enable --now libvirtd.service 2>/dev/null || true
  if [[ -x "$HELPER" ]]; then
    chmod u-s "$HELPER"
    setcap cap_net_admin+ep "$HELPER"
  fi
  mkdir -p "$(dirname "$BRIDGE_CONF")"
  touch "$BRIDGE_CONF"
  grep -qx 'allow qlbr0' "$BRIDGE_CONF" || echo 'allow qlbr0' >>"$BRIDGE_CONF"
  chmod 644 "$BRIDGE_CONF"
  echo "host-setup: applied fixes; re-run '$0' (check mode) to confirm"
fi

echo "== distribution: $(detect_distro)"

if [[ -n "$(id -Gn 2>/dev/null | tr ' ' '\n' | grep -x kvm)" || -w /dev/kvm ]]; then
  ok "/dev/kvm writable"
else
  miss "/dev/kvm writable" "add your user to the kvm group and log in again, or run: sudo chmod a+rw /dev/kvm (temporary)"
fi

for tool in qemu-system-x86_64 qemu-img swtpm xorriso virsh; do
  if command -v "$tool" >/dev/null 2>&1; then ok "$tool"; else miss "$tool" "run: sudo $0 --fix"; fi
done

if [[ -x "$HELPER" ]] && getcap "$HELPER" 2>/dev/null | grep -q 'cap_net_admin=ep'; then
  ok "qemu-bridge-helper has cap_net_admin"
else
  miss "qemu-bridge-helper cap_net_admin" "run: sudo $0 --fix"
fi

if grep -qx 'allow qlbr0' "$BRIDGE_CONF" 2>/dev/null; then
  ok "$BRIDGE_CONF allows qlbr0"
else
  miss "$BRIDGE_CONF allows qlbr0" "run: sudo $0 --fix"
fi

if [[ -n "${QLEAN_OVMF_CODE:-}" && -n "${QLEAN_OVMF_VARS:-}" ]]; then
  ok "OVMF via QLEAN_OVMF_CODE/QLEAN_OVMF_VARS"
else
  found=0
  for pair in "${OVMF_PAIRS[@]}"; do
    code="${pair%%:*}"; vars="${pair##*:}"
    if [[ -f "$code" && -f "$vars" ]]; then ok "OVMF ($code)"; found=1; break; fi
  done
  [[ $found -eq 1 ]] || miss "OVMF firmware" "run: sudo $0 --fix, or export QLEAN_OVMF_CODE and QLEAN_OVMF_VARS"
fi

if [[ -e /dev/vhost-vsock ]]; then ok "/dev/vhost-vsock (Linux guests only)"; else echo "note     /dev/vhost-vsock absent (fine for Windows-only use)"; fi

# libvirt's `qlean` NAT network answers DHCP from the host (dnsmasq on 192.168.221.1).
# A host firewall with a default-deny inbound policy drops those DHCP requests, so
# guests never get a lease even though ping to the bridge works. Rules cannot be
# inspected unprivileged, so an active firewall is reported with its fix command.
FIREWALL_FIX=""
if systemctl is-active --quiet ufw 2>/dev/null; then FIREWALL_FIX="ufw allow in on qlbr0"; fi
if systemctl is-active --quiet firewalld 2>/dev/null; then FIREWALL_FIX="firewall-cmd --permanent --zone=trusted --add-interface=qlbr0 && firewall-cmd --reload"; fi
if [[ -n "$FIREWALL_FIX" ]]; then
  if [[ "$MODE" == "fix" ]]; then
    # shellcheck disable=SC2086
    sh -c "$FIREWALL_FIX" && ok "host firewall allows traffic on qlbr0 ($FIREWALL_FIX)"
  else
    miss "host firewall must allow qlbr0 traffic" "ufw/firewalld is active; run: sudo $0 --fix  (applies: $FIREWALL_FIX)"
  fi
else
  ok "no default-deny host firewall active (ufw/firewalld inactive)"
fi

if command -v cargo >/dev/null 2>&1; then ok "cargo (to build this tool)"; else miss "cargo" "install rustup: https://rustup.rs"; fi

if [[ $gaps -eq 0 ]]; then
  echo "host-setup: all checks passed"
else
  echo "host-setup: $gaps gap(s) found" >&2
  exit 1
fi
