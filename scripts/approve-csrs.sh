#!/usr/bin/env bash
# Approve pending node CSRs until the named nodes are all Ready. UPI workers (and
# the kubelet-serving certs) join via CSRs that nothing auto-approves on a
# platform:none cluster, so this runs alongside `wait-for install-complete`.
#
#   scripts/approve-csrs.sh <cluster> [node...]
#
# With no node names it approves until CSR_TIMEOUT and exits 0 (fire-and-forget).
# Env: CSR_TIMEOUT (seconds, default 2400), CSR_POLL (seconds between passes).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

CLUSTER="${1:-${CLUSTER:-cluster0}}"
require_cluster_name "$CLUSTER"
shift || true
NODES=("$@")
TIMEOUT="${CSR_TIMEOUT:-2400}"
POLL="${CSR_POLL:-15}"
# Validate at the trust boundary: a non-numeric CSR_TIMEOUT silently becomes
# 0 in $(( )), timing the loop out instantly; a non-numeric CSR_POLL makes
# `sleep` fail and the loop spin hammering the API.
[[ "$TIMEOUT" =~ ^[0-9]+$ ]] || die "CSR_TIMEOUT must be a non-negative integer (seconds), got '$TIMEOUT'"
[[ "$POLL" =~ ^[0-9]+$ ]] || die "CSR_POLL must be a non-negative integer (seconds), got '$POLL'"

require_oc
export KUBECONFIG="$ROOT/clusters/$CLUSTER/auth/kubeconfig"
[[ -f "$KUBECONFIG" ]] || die "no kubeconfig for '$CLUSTER'"

node_ready() {
  [[ "$("$OC" get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" == "True" ]]
}

# Monotonic seconds since boot, not wall clock (immune to NTP steps / manual
# clock changes) and not SECONDS (caller's shell state). /proc/uptime is
# Linux-only, so fall back to Python's monotonic clock; fail loudly rather
# than loop forever on an empty reading (which would make deadline=TIMEOUT
# and `now < deadline` an accidental comparison against a fixed small int).
now() {
  local up
  up="$(cut -d. -f1 /proc/uptime 2>/dev/null)" && [[ "$up" =~ ^[0-9]+$ ]] && { printf '%s\n' "$up"; return; }
  "$PY" -c 'import time; print(int(time.monotonic()))' 2>/dev/null \
    || die "approve-csrs: no monotonic clock available (/proc/uptime and python3 both unavailable)"
}
resolve_python
deadline=$(( $(now) + TIMEOUT ))

while [[ "$(now)" -lt "$deadline" ]]; do
  # Approve every Pending CSR (kubelet bootstrap + serving).
  # A failed `get csr` (API unreachable/auth) must not read as "no pending CSRs":
  # surface it once per pass so a silent stall is debuggable, then keep polling.
  if ! pending="$("$OC" get csr --no-headers 2>/dev/null | awk '$NF=="Pending"{print $1}')"; then
    warn "csr-approve: 'oc get csr' failed (API unreachable?); retrying"
    pending=""
  fi
  if [[ -n "$pending" ]]; then
    # shellcheck disable=SC2086  # $pending is a whitespace-separated CSR name list; splitting is intentional
    if "$OC" adm certificate approve $pending; then
      log "approved: $(echo "$pending" | tr '\n' ' ')"
    else
      warn "csr-approve: approve failed for: $(echo "$pending" | tr '\n' ' ') (will retry next pass)"
    fi
  fi
  if [[ "${#NODES[@]}" -gt 0 ]]; then
    ready=0
    for n in "${NODES[@]}"; do node_ready "$n" && ready=$((ready + 1)); done
    log "nodes Ready: $ready/${#NODES[@]}"
    [[ "$ready" -eq "${#NODES[@]}" ]] && { log "all ${#NODES[@]} node(s) Ready"; exit 0; }
  fi
  sleep "$POLL"
done

[[ "${#NODES[@]}" -eq 0 ]] || die "csr-approve: timed out after ${TIMEOUT}s (${ready:-0}/${#NODES[@]} nodes Ready)"
log "csr-approve: stopped after ${TIMEOUT}s"
