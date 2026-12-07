# shellcheck shell=bash
# Shared helpers for scripts/*. Source from a script that already set ROOT and
# uses `set -euo pipefail`. Safe to source multiple times.
#
#   ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
#   # shellcheck source=scripts/lib.sh
#   source "$ROOT/scripts/lib.sh"

[[ -n "${_VMETAL_LIB_SH:-}" ]] && return 0
_VMETAL_LIB_SH=1

die() { printf '\033[1;31m!!\033[0m %s\n' "$*" >&2; exit 1; }
log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN\033[0m %s\n' "$*"; }

# True when a command is on PATH (probe scripts such as check-prereqs).
have() { command -v "$1" >/dev/null 2>&1; }

# Scratch lives in the repo, not /tmp: /tmp is tmpfs on most hosts, so a multi-GiB
# ISO staged there eats RAM and vanishes on reboot. Exporting TMPDIR redirects
# every mktemp in this script too.
SCRATCH="${ROOT:?set ROOT before sourcing lib.sh}/.scratch"
mkdir -p "$SCRATCH"
export TMPDIR="$SCRATCH"

# Reproducible-build env: same inputs -> same outputs regardless of host
# locale/timezone/clock. Default SOURCE_DATE_EPOCH to HEAD commit time (0 if none).
# C.UTF-8 (not bare C): Ansible/Python require a UTF-8 locale encoding.
# TZ/LC_ALL are forced, not defaulted: ${TZ:-UTC} would preserve a caller's
# America/New_York (or empty) TZ, making outputs host-dependent exactly when
# the operator's shell differs -- e.g. an ISO built in Europe/Warsaw vs UTC.
export LC_ALL="C.UTF-8"
export TZ="UTC"
if [[ -z "${SOURCE_DATE_EPOCH:-}" ]]; then
  SOURCE_DATE_EPOCH="$(git -C "$ROOT" log -1 --format=%ct 2>/dev/null || echo 0)"
  export SOURCE_DATE_EPOCH
fi
export PYTHONHASHSEED="${PYTHONHASHSEED:-0}"

# One live run per <name>: hold an flock for this process's lifetime so a
# double-click / rerun cannot overlap the install (clear_install_artifacts,
# setup.yml, BMC power actions) with itself. Kernel lock: a crashed holder
# releases it, so a stale lock file never blocks a later resume. Fixed-size.
acquire_lock() {
  local name="${1:?lock name}"
  command -v flock >/dev/null 2>&1 || die "flock required (util-linux) for run lock '$name'"
  mkdir -p "$SCRATCH/locks"
  exec 9>"$SCRATCH/locks/${name}.lock"
  flock -n 9 || die "another '$name' run holds $SCRATCH/locks/${name}.lock (already running?)"
  log "run lock '$name' held"
}

# CLUSTER names become paths, domain labels, and libvirt names.
require_cluster_name() {
  local c="${1:-}"
  [[ "$c" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die "invalid CLUSTER name '$c' (use alnum/underscore/hyphen)"
}

# Prefer the project venv, then PATH. Sets PY for the caller.
resolve_python() {
  # shellcheck disable=SC2034  # PY is for the caller
  if [[ -x "${ROOT}/.venv/bin/python" ]]; then PY="${ROOT}/.venv/bin/python"; else PY="python3"; fi
}

# Sets AP (and PY) for the caller.
resolve_ansible() {
  if [[ -x "${ROOT}/.venv/bin/ansible-playbook" ]]; then
    AP="${ROOT}/.venv/bin/ansible-playbook"
  else
    command -v ansible-playbook >/dev/null 2>&1 || die "ansible-playbook not found, run scripts/bootstrap.sh"
    AP="ansible-playbook"
  fi
  resolve_python
}

# Run a playbook from ansible/ (where ansible.cfg + inventory live). AP must be set.
ap() { ( cd "$ROOT/ansible" && "$AP" "$@" ); }

# Prefer the bootstrapped client, then PATH.
# Sets OC; returns 1 when no client exists (use require_oc to make that fatal).
resolve_oc() {
  OC="${ROOT}/build/openshift-install/oc"
  [[ -x "$OC" ]] || OC="$(command -v oc || true)"
  [[ -n "${OC:-}" && -x "$OC" ]]
}

require_oc() { resolve_oc || die "oc not found (run scripts/bootstrap.sh, or put oc on PATH)"; }

resolve_openshift_install() {
  OI="${ROOT}/build/openshift-install/openshift-install"
  [[ -x "$OI" ]] || OI="$(command -v openshift-install || true)"
  [[ -n "${OI:-}" && -x "$OI" ]] || die "openshift-install not found; run scripts/bootstrap.sh"
}

# True when qemu:///system is reachable without sudo.
have_libvirt_access() { [[ "$(id -u)" == 0 ]] || grep -qw libvirt < <(id -nG 2>/dev/null); }

# libvirt become flags used by ansible (skip sudo when already in the group).
# Sets BECOME for the caller.
libvirt_become_args() {
  # shellcheck disable=SC2034  # BECOME is for the caller
  if have_libvirt_access; then BECOME=(-e use_become=false); else BECOME=(); fi
}

# virsh against qemu:///system, with sudo when the user is not in libvirt.
# Sets VIRSH for the caller.
resolve_virsh() {
  local uri="${LIBVIRT_URI:-qemu:///system}"
  # shellcheck disable=SC2034  # VIRSH is for the caller
  if have_libvirt_access; then VIRSH=(virsh -c "$uri"); else VIRSH=(sudo virsh -c "$uri"); fi
}

# Dump topology JSON to a temp file; caller must rm. Prints path on stdout.
dump_topology() {
  local topo
  topo="$(mktemp)"
  ( cd "${ROOT}/ansible" && "$AP" lifecycle/dump-topology.yml -e out="$topo" ) >/dev/null \
    || { rm -f "$topo"; die "dump-topology failed"; }
  printf '%s\n' "$topo"
}

# Clear installer state that is safe to regenerate. Never deletes auth/ (live
# kubeconfig / kubeadmin password). Use FORCE_AUTH_WIPE=1 only when intentional.
clear_install_artifacts() {
  local dir="${1:?cluster dir}"
  [[ -d "$dir" ]] || return 0
  log "Clearing previous build artifacts in $dir (keeping auth/)"
  rm -rf "$dir/openshift"
  rm -f "$dir"/*.ign \
        "$dir"/agent.*.iso \
        "$dir/.openshift_install_state.json" \
        "$dir/.openshift_install.log"
  if [[ "${FORCE_AUTH_WIPE:-}" == "1" ]]; then
    log "FORCE_AUTH_WIPE=1: removing $dir/auth"
    rm -rf "$dir/auth"
  fi
}

# Start a short-lived HTTP server for ISO/PXE artifacts. Binds to 127.0.0.1 for
# Redfish/virtual-media; pass bind=0.0.0.0 or a gateway IP for PXE guests.
# Sets http_pid; caller should trap kill.
start_http_server() {
  local port="${1:?port}"
  local dir="${2:?dir}"
  local bind="${3:-127.0.0.1}"
  local probe="${4:-}"
  "$PY" -m http.server "$port" --bind "$bind" --directory "$dir" \
    >"$SCRATCH/iso-http.log" 2>&1 &
  http_pid=$!
  # Give the process a moment to bind (or fail); die if it exited.
  sleep 0.3
  kill -0 "$http_pid" 2>/dev/null \
    || die "HTTP server failed to start on ${bind}:${port} (see $SCRATCH/iso-http.log)"
  if [[ -n "$probe" ]]; then
    local url="http://127.0.0.1:${port}/${probe}"
    # When bound to a non-loopback address, still probe via that address if needed.
    if [[ "$bind" != "127.0.0.1" && "$bind" != "0.0.0.0" && "$bind" != "::" ]]; then
      url="http://${bind}:${port}/${probe}"
    fi
    local _
    for _ in $(seq 1 10); do
      curl -fsS --max-time 3 -o /dev/null "$url" && return 0
      kill -0 "$http_pid" 2>/dev/null || die "HTTP server died (see $SCRATCH/iso-http.log)"
      sleep 1
    done
    die "HTTP server not serving ${probe} on ${bind}:${port} (port in use? see $SCRATCH/iso-http.log)"
  fi
}
