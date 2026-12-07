#!/usr/bin/env bash
# Bootstrap the host: Python venv + deps, Ansible collection, openshift-install,
# and a self-signed TLS cert for the sushy Redfish emulator.
# Idempotent: skips anything already present. Re-run with FORCE=1 to refresh.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SCRIPT_DIR"

# --- config (override via env) ---
# Host must be x86_64: domain XML, OVMF paths and the RHCOS release image are
# all x86_64-only. Probe instead of assuming, so aarch64 fails fast here
# instead of with a confusing 404 from the mirror.
ARCH="${ARCH:-$(uname -m)}"
case "$ARCH" in
  x86_64) ;;
  *) echo "!! unsupported host architecture '$ARCH': this lab is x86_64-only" >&2; exit 1 ;;
esac
OCP_CHANNEL="${OCP_CHANNEL:-stable}"      # stable | latest | fast | candidate
OCP_VERSION="${OCP_VERSION:-}"            # e.g. 4.16.7; empty = newest in channel
BUILD_DIR="$SCRIPT_DIR/build"                # downloaded/generated artifacts
CERTS_DIR="$SCRIPT_DIR/certs"                # local TLS material
INSTALL_DIR="$BUILD_DIR/openshift-install"   # self-contained: never touches the system
MIRROR="https://mirror.openshift.com/pub/openshift-v4/${ARCH}/clients/ocp"
RELEASE_PATH="${OCP_VERSION:-$OCP_CHANNEL}"
TARBALL="$BUILD_DIR/openshift-install-linux.tar.gz"
mkdir -p "$BUILD_DIR" "$CERTS_DIR"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }

# Download to a temp name, rename only on success: an interrupted run (Ctrl-C,
# kill, network drop) must not leave a truncated artifact at the final path,
# where the existence checks below would reuse it forever. Rerun-safe.
fetch() { curl -fL --retry 3 --connect-timeout 30 -o "$1.tmp" "$2" && mv -f "$1.tmp" "$1"; }

# Verify a downloaded file against the publisher's sha256sum.txt before it is
# extracted/executed. Usage: verify_sha256 <file> <sum-url> <basename>
# Same-origin as the artifact (mirror.openshift.com over TLS), so this catches
# truncation/corruption and mirror compromise short of full TLS-MITM; it is not
# a signature. Fails closed: a missing/unparseable checksum aborts the run,
# except callers that pass `|| true` for the optional oc-mirror.
verify_sha256() {
  local file="$1" sum_url="$2" base="$3" expected actual
  expected="$(curl -fsSL --retry 3 "$sum_url" | awk -v b="$base" '$2==b{print $1; exit}')"
  [[ -n "$expected" ]] || { warn "no sha256 for $base in $sum_url; refusing unverified artifact"; return 1; }
  actual="$(sha256sum "$file" | awk '{print $1}')"
  [[ "$actual" == "$expected" ]] || { warn "sha256 mismatch for $file (want $expected, got $actual)"; return 1; }
  log "verified $base sha256"
}

# --- 1. Python venv + deps ---
if [[ ! -d .venv || -n "${FORCE:-}" ]]; then
  log "Creating Python venv (.venv)"
  # Pinned by requirements.txt (+requirements-dev.txt for DEV=1); regenerate
  # with: uv pip compile --python-version 3.12 --python-platform x86_64-unknown-linux-gnu
  command -v uv >/dev/null 2>&1 \
    || { warn "uv not found; install it: curl -LsSf https://astral.sh/uv/install.sh | sh"; exit 1; }
  uv venv --python 3.12
  uv pip install --python .venv/bin/python -r requirements.txt
  if [[ -n "${DEV:-}" ]]; then uv pip install --python .venv/bin/python -r requirements-dev.txt; fi
  [[ -z "${DEV:-}" ]] && log "(dev tools skipped; DEV=1 make bootstrap adds yamllint/ansible-lint/matplotlib)"
else
  log "venv exists, skipping (FORCE=1 to recreate)"
fi

# --- 2. Ansible collection ---
# Skip when every pinned collection already matches requirements.yml exactly:
# `ansible-galaxy collection install` re-downloads + reinstalls regardless,
# so a no-op rerun cost a full network round-trip for nothing. FORCE=1 (or a
# version drift) still reinstalls.
collections_present() {
  local list name want
  list="$(./.venv/bin/ansible-galaxy collection list 2>/dev/null || true)"
  for name in community.libvirt community.general kubernetes.core community.docker; do
    want="$(grep -E "^[[:space:]]*- name:[[:space:]]*${name}([[:space:]]+#.*)?$" -A1 ansible/requirements.yml \
      | grep -E '^[[:space:]]*version:' | head -1 | sed -E 's/.*version:[[:space:]]*"?([^"]*)"?/\1/; s/[[:space:]]+$//; s/[[:space:]]+#.*//')"
    [[ -n "$want" ]] || return 1
    grep -qE "^${name}[[:space:]]+${want}[[:space:]]*$" <<<"$list" || return 1
  done
}
if [[ -z "${FORCE:-}" ]] && collections_present; then
  log "Ansible collections present at pinned versions, skipping (FORCE=1 to refresh)"
else
  log "Installing community.libvirt collection"
  ./.venv/bin/ansible-galaxy collection install -r ansible/requirements.yml \
    ${FORCE:+--force}
fi

# --- 3. openshift-install (self-contained; lives in ./build/openshift-install) ---
if [[ -x "$INSTALL_DIR/openshift-install" && -z "${FORCE:-}" ]]; then
  log "openshift-install present ($("$INSTALL_DIR/openshift-install" version | head -1))"
else
  if [[ ! -f "$TARBALL" || -n "${FORCE:-}" ]]; then
    log "Downloading openshift-install ($RELEASE_PATH, $ARCH)"
    fetch "$TARBALL" "${MIRROR}/${RELEASE_PATH}/openshift-install-linux.tar.gz"
    verify_sha256 "$TARBALL" "${MIRROR}/${RELEASE_PATH}/sha256sum.txt" "openshift-install-linux.tar.gz"
  else
    log "$TARBALL present, verifying before extract"
    verify_sha256 "$TARBALL" "${MIRROR}/${RELEASE_PATH}/sha256sum.txt" "openshift-install-linux.tar.gz"
  fi
  log "Extracting openshift-install into $INSTALL_DIR"
  mkdir -p "$INSTALL_DIR"
  tar -xzf "$TARBALL" -C "$INSTALL_DIR" openshift-install
  chmod 0755 "$INSTALL_DIR/openshift-install"
fi

# matching oc client (the system oc may be too old; `oc adm node-image` needs 4.17+)
if [[ -x "$INSTALL_DIR/oc" && -z "${FORCE:-}" ]]; then
  log "oc present ($("$INSTALL_DIR/oc" version --client 2>/dev/null | head -1))"
else
  OC_TARBALL="$BUILD_DIR/openshift-client-linux.tar.gz"
  log "Downloading oc client ($RELEASE_PATH, $ARCH)"
  fetch "$OC_TARBALL" "${MIRROR}/${RELEASE_PATH}/openshift-client-linux.tar.gz"
  verify_sha256 "$OC_TARBALL" "${MIRROR}/${RELEASE_PATH}/sha256sum.txt" "openshift-client-linux.tar.gz"
  tar -xzf "$OC_TARBALL" -C "$INSTALL_DIR" oc
  chmod 0755 "$INSTALL_DIR/oc"
fi

# coreos-installer (embeds ignition into the RHCOS live ISO for UPI installs).
# A single static binary, kept in build/ alongside the other self-contained tools.
if [[ -x "$BUILD_DIR/coreos-installer" && -z "${FORCE:-}" ]]; then
  log "coreos-installer present"
else
  log "Downloading coreos-installer ($ARCH)"
  fetch "$BUILD_DIR/coreos-installer" \
    "https://mirror.openshift.com/pub/openshift-v4/${ARCH}/clients/coreos-installer/latest/coreos-installer"
  verify_sha256 "$BUILD_DIR/coreos-installer" \
    "https://mirror.openshift.com/pub/openshift-v4/${ARCH}/clients/coreos-installer/latest/sha256sum.txt" \
    "coreos-installer"
  chmod 0755 "$BUILD_DIR/coreos-installer"
fi

# oc-mirror (v2): mirrors operator catalogs for fully air-gapped Day-2 operators
# (make mirror-operators). Optional; only needed for a true air gap.
if [[ -x "$INSTALL_DIR/oc-mirror" && -z "${FORCE:-}" ]]; then
  log "oc-mirror present"
else
  OCM_TARBALL="$BUILD_DIR/oc-mirror.tar.gz"
  log "Downloading oc-mirror ($RELEASE_PATH, $ARCH)"
  # Optional: warn-only on failure (existing behaviour). sha256sum.txt has no
  # oc-mirror entry on stable, so verify when an entry exists, else extract
  # unverified with a loud warning rather than blocking the whole bootstrap.
  if fetch "$OCM_TARBALL" "${MIRROR}/${RELEASE_PATH}/oc-mirror.tar.gz"; then
    if verify_sha256 "$OCM_TARBALL" "${MIRROR}/${RELEASE_PATH}/sha256sum.txt" "oc-mirror.tar.gz"; then
      tar -xzf "$OCM_TARBALL" -C "$INSTALL_DIR" oc-mirror && chmod 0755 "$INSTALL_DIR/oc-mirror"
    else
      warn "oc-mirror.tar.gz unverified (no checksum published for $RELEASE_PATH); extracting anyway"
      tar -xzf "$OCM_TARBALL" -C "$INSTALL_DIR" oc-mirror && chmod 0755 "$INSTALL_DIR/oc-mirror"
    fi
  else
    warn "oc-mirror download failed (only needed for air-gapped operators; make mirror-operators)"
  fi
fi

# --- 4. TLS cert for sushy-emulator ---
# Regenerate when missing OR expired/near-expiry: certs carry UTC validity
# instants vs the wall clock (a stepped-back host clock can also make a fresh
# cert "not yet valid"; -checkend 86400 surfaces expiry a day early, and a
# malformed file fails the check -> regenerate instead of dying at serve time).
if [[ ! -f "$CERTS_DIR/localhost-cert.pem" || ! -f "$CERTS_DIR/localhost-key.pem" || -n "${FORCE:-}" ]] \
   || ! openssl x509 -in "$CERTS_DIR/localhost-cert.pem" -noout -checkend 86400 >/dev/null 2>&1; then
  log "Generating self-signed TLS cert in $CERTS_DIR"
  openssl req -x509 -newkey rsa:4096 -nodes -days 365 \
    -keyout "$CERTS_DIR/localhost-key.pem" -out "$CERTS_DIR/localhost-cert.pem" -subj "/CN=localhost"
else
  log "TLS cert exists, skipping"
fi

# --- 5. pull-secret check ---
if [[ ! -s pull-secret.json ]]; then
  warn "pull-secret.json missing, download from https://console.redhat.com/openshift/install/pull-secret"
fi

# --- 6. modular libvirt sockets (offer to enable; make up fails without them) ---
if systemctl cat virtqemud.socket >/dev/null 2>&1; then
  off=""
  for d in virtqemud virtnetworkd virtstoraged; do
    systemctl is-active --quiet "$d.socket" 2>/dev/null || off="$off $d.socket"
  done
  if [[ -n "$off" ]]; then
    log "Modular libvirt sockets inactive:$off ('make up' needs them)"
    if [[ -t 0 ]]; then
      read -r -p "  Enable now? sudo systemctl enable --now$off [Y/n] " ans
      # shellcheck disable=SC2086  # $off holds both socket unit names; splitting is intentional
      [[ "$ans" == [nN]* ]] || { sudo systemctl enable --now $off && log "enabled:$off"; }
    else
      log "non-interactive; enable manually: sudo systemctl enable --now$off"
    fi
  fi
fi

log "Bootstrap complete."
echo
echo "Next:"
echo "  source .venv/bin/activate"
echo "  export PATH=\"$INSTALL_DIR:\$PATH\"   # use the self-contained installer"
echo "  cd ansible && ansible-playbook lifecycle/setup.yml   # -K if not in libvirt group"
