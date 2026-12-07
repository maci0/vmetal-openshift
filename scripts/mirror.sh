#!/usr/bin/env bash
# Mirror registry for disconnected installs. Runs a TLS registry:2 container on
# the host (machine gateway), then mirrors the OpenShift release into it with
# `oc adm release mirror`. The CA it emits (certs/mirror/ca.pem) is injected into
# install-config as additionalTrustBundle when a cluster has `disconnected: true`.
# Mirrors the FRR/NFS/HAProxy host-appliance pattern.
#
#   scripts/mirror.sh [cluster] up        # start the registry only
#   scripts/mirror.sh [cluster] down      # stop the registry
#   scripts/mirror.sh [cluster] release   # start + mirror the release (default)
#   scripts/mirror.sh [cluster] operators # start + mirror operator catalogs (oc-mirror)
#
# Env: MIRROR_PORT (5000), OCP_VERSION (else the bootstrapped installer's version).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

# Allow `mirror.sh release` (action-first) as well as `mirror.sh cluster0 release`.
if [[ "${1:-}" =~ ^(up|down|release|operators)$ ]]; then
  ACTION="$1"
  CLUSTER="${CLUSTER:-cluster0}"
else
  CLUSTER="${1:-${CLUSTER:-cluster0}}"
  ACTION="${2:-release}"
fi
require_cluster_name "$CLUSTER"
acquire_lock "mirror-${CLUSTER}"
PORT="${MIRROR_PORT:-5000}"
NAME="vmetal-mirror"
CERTS="$ROOT/certs/mirror"
DATA="$ROOT/build/mirror/data"
ARCH="${ARCH:-$(uname -m)}"
case "$ARCH" in
  x86_64) ;;
  *) die "unsupported host architecture '$ARCH': this lab is x86_64-only" ;;
esac

resolve_ansible
resolve_openshift_install
resolve_oc || OC=""
# This script stays bash (the registry container is not split into a playbook)
# because its main job, `oc adm release mirror`, has no Ansible module. The CLI is
# docker/podman compatible for `run`. The host appliances that are pure containers
# (haproxy/nfs/frr) use community.docker via ansible/tasks/container_runtime.yml.
ENGINE="$(command -v docker || command -v podman || true)"
[[ -n "$ENGINE" ]] || die "need docker or podman for the mirror registry"
command -v jq >/dev/null || die "jq required"

# Machine gateway = where the registry listens and what the nodes pull from.
gw() {
  local topo
  topo="$(dump_topology)"
  jq -r --arg c "$CLUSTER" '.[] | select(.name==$c) | .machine_gateway' "$topo"
  rm -f "$topo"
}

if [[ "$ACTION" == "down" ]]; then
  if "$ENGINE" rm -f "$NAME" >/dev/null 2>&1; then log "removed $NAME"; else log "$NAME not running"; fi
  exit 0
fi

GW="$(gw)"; [[ -n "$GW" ]] || die "could not resolve machine_gateway for '$CLUSTER'"
REG="${GW}:${PORT}"

# Self-signed TLS cert valid for the gateway IP (and localhost); the cert is its
# own CA, injected as the install-config trust bundle. Regenerate when the
# gateway SAN no longer matches (cluster addressing changed).
need_cert=false
if [[ ! -s "$CERTS/cert.pem" || ! -s "$CERTS/key.pem" || ! -s "$CERTS/ca.pem" ]]; then
  need_cert=true
elif ! openssl x509 -in "$CERTS/cert.pem" -noout -checkend 0 >/dev/null 2>&1; then
  # Wall-clock expiry check (certs encode UTC instants; openssl compares
  # against the system clock). Without this an expired mirror cert -- whose
  # CA copy is baked into every disconnected install-config's trust bundle --
  # breaks image pulls long after the 3650d window, with no signal here.
  log "Mirror cert expired; regenerating"
  need_cert=true
elif ! grep -q "IP Address:${GW}" < <(openssl x509 -in "$CERTS/cert.pem" -noout -ext subjectAltName 2>/dev/null); then
  log "Mirror cert SAN missing $GW; regenerating"
  need_cert=true
fi
if $need_cert; then
  log "Generating mirror TLS cert (SAN: $GW)"
  mkdir -p "$CERTS"
  openssl req -x509 -newkey rsa:4096 -nodes -days 3650 \
    -keyout "$CERTS/key.pem" -out "$CERTS/cert.pem" -subj "/CN=$GW" \
    -addext "subjectAltName=IP:${GW},IP:127.0.0.1,DNS:localhost"
  cp -f "$CERTS/cert.pem" "$CERTS/ca.pem"   # self-signed: cert == CA (the trust bundle)
fi

# Start (or restart) the registry on the host network.
if ! grep -qx "$NAME" < <("$ENGINE" ps --filter "name=^/${NAME}$" --filter status=running --format '{{.Names}}' 2>/dev/null) \
   && ! grep -qx "$NAME" < <("$ENGINE" ps --filter "name=$NAME" --filter status=running --format '{{.Names}}'); then
  mkdir -p "$DATA"
  "$ENGINE" rm -f "$NAME" >/dev/null 2>&1 || true
  log "Starting mirror registry ($REG)"
  # Pinned version+digest (was floating `registry:2`); bump deliberately.
  "$ENGINE" run -d --name "$NAME" --restart unless-stopped --network host \
    -v "$DATA:/var/lib/registry:Z" -v "$CERTS:/certs:ro,Z" \
    -e "REGISTRY_HTTP_ADDR=${GW}:${PORT}" \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/cert.pem \
    -e REGISTRY_HTTP_TLS_KEY=/certs/key.pem \
    docker.io/library/registry:2.8.3@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373 >/dev/null
  sleep 2
fi
# The registry binds the machine gateway only (never 0.0.0.0): reachable at $REG
# from cluster nodes, and on the host via the same address. Probe with the CA
# bundle so a TLS regression fails here instead of being masked by -k.
curl -s --cacert "$CERTS/ca.pem" --max-time 5 "https://${REG}/v2/" >/dev/null \
  || die "registry not responding at https://${REG}/v2/"
log "Registry up: https://${REG} (CA: $CERTS/ca.pem)"
[[ "$ACTION" == "up" ]] && exit 0

# Mirror operator catalogs for fully air-gapped Day-2 operators (oc-mirror v2).
# The ImageSetConfiguration is rendered into clusters/<c>/ when the cluster is
# disconnected and ocp_minor is set (see make configs).
if [[ "$ACTION" == "operators" ]]; then
  IMGSET="$ROOT/clusters/$CLUSTER/imageset-config.yaml"
  [[ -f "$IMGSET" ]] || die "no $IMGSET: set 'disconnected: true' + ocp_minor in group_vars, then 'make configs'"
  OCM="$ROOT/build/openshift-install/oc-mirror"; [[ -x "$OCM" ]] || OCM="$(command -v oc-mirror || true)"
  [[ -n "$OCM" && -x "$OCM" ]] || die "oc-mirror not found; run scripts/bootstrap.sh"
  [[ -s pull-secret.json ]] || die "pull-secret.json required to mirror operator images"
  WORK="$ROOT/build/mirror/ocmirror"; mkdir -p "$WORK"
  log "Mirroring operator catalog + packages into $REG (large, slow)"
  "$OCM" --config "$IMGSET" --workspace "file://$WORK" \
    --authfile pull-secret.json --dest-tls-verify=true "docker://$REG" --v2
  log "Operators mirrored. Apply the cluster side:"
  log "  oc apply -f clusters/$CLUSTER/operator-catalog.yaml   # CatalogSource + ImageDigestMirrorSet"
  log "Then make lvms/metallb/virt use source: vmetal-operators automatically (disconnected)."
  exit 0
fi

# Mirror the release. Version = OCP_VERSION or the bootstrapped installer's version.
[[ -n "$OI" && -x "$OI" ]] || die "openshift-install not found; run scripts/bootstrap.sh"
[[ -n "$OC" && -x "$OC" ]] || die "oc not found; run scripts/bootstrap.sh"
[[ -s pull-secret.json ]] || die "pull-secret.json required to mirror from quay.io"
VER="${OCP_VERSION:-$("$OI" version | awk '/^openshift-install/{print $2; exit}')}"
[[ -n "$VER" ]] || die "could not determine OCP version"
log "Mirroring OpenShift $VER release into $REG/openshift/release (large, slow)"
"$OC" adm release mirror --certificate-authority="$CERTS/ca.pem" \
  --registry-config=pull-secret.json \
  --from="quay.io/openshift-release-dev/ocp-release:${VER}-${ARCH}" \
  --to="${REG}/openshift/release" \
  --to-release-image="${REG}/openshift/release:${VER}"
log "Mirror complete. Set 'disconnected: true' on the cluster and rebuild configs."
