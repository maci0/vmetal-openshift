#!/usr/bin/env bash
# Render docs/diagrams/*.mmd to light + dark SVGs for the doc <picture> embeds.
# Run after editing any .mmd source. Needs mmdc (mermaid-cli) or bunx.
#   make diagrams   (or: tools/render-diagrams.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
MMDC="$(command -v mmdc || echo 'bunx @mermaid-js/mermaid-cli@12.2.0')"

# Each mmdc invocation spawns its own headless Chromium (~1.2s); 16 diagrams x
# 2 themes sequentially is ~40s of pure process startup. Render in parallel
# (bounded by JOBS, default nproc) and surface failures via wait's status.
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
render() {
  local m="$1" base="${1%.mmd}"
  # shellcheck disable=SC2086  # MMDC may be a two-word "bunx <pkg>" command.
  $MMDC -i "$m" -o "${base}.svg"      -c tools/mermaid-light.json -b transparent >/dev/null 2>&1 \
    && $MMDC -i "$m" -o "${base}-dark.svg" -c tools/mermaid-dark.json  -b transparent >/dev/null 2>&1
}
pids=()
n=0
for m in docs/diagrams/*.mmd; do
  render "$m" &
  pids+=($!)
  n=$((n + 1))
  while (( ${#pids[@]} >= JOBS )); do
    alive=()
    for p in "${pids[@]}"; do
      kill -0 "$p" 2>/dev/null && alive+=("$p")
    done
    (( ${#alive[@]} < JOBS )) && break
    sleep 0.2
  done
done
failed=0
for p in "${pids[@]}"; do wait "$p" || failed=1; done
[[ "$failed" -eq 0 ]] || { echo "FAIL: a diagram render failed" >&2; exit 1; }
echo "rendered $n diagram(s) (light + dark SVG)"
