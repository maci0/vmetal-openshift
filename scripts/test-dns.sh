#!/usr/bin/env bash
# Test that each cluster domain resolves via the host resolver.
#   scripts/test-dns.sh [cluster]      (or CLUSTER=...)
#   CLUSTER=prod BASE_DOMAIN=ocp.lab RESOLVER=192.168.122.1 scripts/test-dns.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

CLUSTER="${1:-${CLUSTER:-cluster0}}"
require_cluster_name "$CLUSTER"
BASE_DOMAIN="${BASE_DOMAIN:-ocp.lab}"

names=(
  "api.${CLUSTER}.${BASE_DOMAIN}"
  "api-int.${CLUSTER}.${BASE_DOMAIN}"
  "test.apps.${CLUSTER}.${BASE_DOMAIN}"
)

resolver=${RESOLVER:-}
if [[ -n "$resolver" ]]; then
  dig_args=("@${resolver}")
else
  dig_args=()
fi

echo "Testing DNS resolution for ${CLUSTER}.${BASE_DOMAIN}"
for name in "${names[@]}"; do
  if command -v dig >/dev/null 2>&1; then
    if grep -qE '^[0-9]+' < <(dig "${dig_args[@]}" +short "${name}"); then
      echo "OK  ${name}"
    else
      echo "FAIL ${name}"
      exit 1
    fi
  else
    if getent ahosts "${name}" >/dev/null 2>&1; then
      echo "OK  ${name}"
    else
      echo "FAIL ${name}"
      exit 1
    fi
  fi
done

echo "All required names resolved."
