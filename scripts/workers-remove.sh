#!/usr/bin/env bash
# Remove a cluster's day-2 workers: cordon + drain + delete them from the cluster,
# then destroy and undefine their VMs.
#   scripts/workers-remove.sh [cluster]      (or CLUSTER=...)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

CLUSTER="${1:-${CLUSTER:-cluster0}}"
require_cluster_name "$CLUSTER"
acquire_lock "install-${CLUSTER}"

resolve_ansible
require_oc
command -v jq >/dev/null || die "jq required"

kubeconfig="$ROOT/clusters/$CLUSTER/auth/kubeconfig"
[[ -f "$kubeconfig" ]] || die "no kubeconfig for '$CLUSTER'"
export KUBECONFIG="$kubeconfig"

libvirt_become_args

topo="$(dump_topology)"
mapfile -t WORKERS < <(jq -r --arg c "$CLUSTER" '.[] | select(.name==$c) | .day2_workers[].fullname' "$topo")
rm -f "$topo"
[[ "${#WORKERS[@]}" -gt 0 ]] || die "cluster '$CLUSTER' has no day2_workers"
log "Removing ${#WORKERS[@]} worker(s): ${WORKERS[*]}"

failed=0
for w in "${WORKERS[@]}"; do
  if "$OC" get node "$w" >/dev/null 2>&1; then
    log "draining $w"
    # A failed cordon/drain/delete must not read as removed: the node and its
    # pods stay, and the VM teardown below would orphan a live node object.
    "$OC" adm cordon "$w" || { warn "cordon failed for $w (continuing drain attempt)"; }
    if ! "$OC" adm drain "$w" --ignore-daemonsets --delete-emptydir-data --force --timeout=180s; then
      warn "drain failed for $w"
      failed=1
      continue
    fi
    "$OC" delete node "$w" || { warn "delete node failed for $w"; failed=1; }
  fi
done

log "Destroying worker VMs"
ap lifecycle/workers.yml -e cluster_name="$CLUSTER" -e worker_action=remove "${BECOME[@]}"
[[ "$failed" -eq 0 ]] || die "some worker node(s) could not be drained/deleted (see warnings above); VMs removed but node objects may remain — inspect with 'kubectl get nodes'"
log "done"
