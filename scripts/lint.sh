#!/usr/bin/env bash
# Offline checks: no libvirt, no root. Safe to run in CI.
#   * ansible syntax-check (all playbooks)
#   * yamllint / ansible-lint / shellcheck (missing analyzer = failure, never a silent skip)
#   * ruff + black + mypy over tools/ and tests/
#   * offline template render + XML validation
#   * render install/agent configs + YAML parse
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

# Absolute paths: the checks below cd around.
resolve_ansible
if [[ -x "$ROOT/.venv/bin/yamllint" ]]; then YAMLLINT="$ROOT/.venv/bin/yamllint"; else YAMLLINT="yamllint"; fi
if [[ -x "$ROOT/.venv/bin/ansible-lint" ]]; then ANSIBLELINT="$ROOT/.venv/bin/ansible-lint"; else ANSIBLELINT="ansible-lint"; fi

pass() { printf '\033[1;32mPASS\033[0m %s\n' "$*"; }

echo "== ansible syntax-check =="
# Auto-discover playbooks so new ones cannot silently skip CI.
mapfile -t PLAYBOOKS < <(cd ansible && compgen -G 'lifecycle/*.yml' && compgen -G 'day2/*.yml' && compgen -G 'appliances/*.yml' | sort -u)
[[ "${#PLAYBOOKS[@]}" -gt 0 ]] || { echo "no playbooks found under ansible/" >&2; exit 1; }
( cd ansible && "$AP" --syntax-check "${PLAYBOOKS[@]}" >/dev/null )
pass "playbooks parse (${#PLAYBOOKS[@]})"

echo "== yamllint =="
[[ -x "$YAMLLINT" ]] || command -v "$YAMLLINT" >/dev/null 2>&1 || { echo "yamllint not installed (see requirements-dev.txt)" >&2; exit 1; }
"$YAMLLINT" -c "$ROOT/.yamllint" ansible/ .ansible-lint .pre-commit-config.yaml .github/workflows/lint.yml
pass "yaml clean"

echo "== ansible-lint =="
[[ -x "$ANSIBLELINT" ]] || command -v "$ANSIBLELINT" >/dev/null 2>&1 || { echo "ansible-lint not installed (see requirements-dev.txt)" >&2; exit 1; }
( cd ansible && "$ANSIBLELINT" -q )
pass "ansible-lint (production profile)"

echo "== shellcheck =="
command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not installed" >&2; exit 1; }
# -S style: no severity downgrade; tree is clean at every severity.
shellcheck -S style scripts/*.sh scripts/*/*.sh hooks/qemu tools/render-diagrams.sh
pass "shell clean"

echo "== python (ruff / black / mypy) =="
command -v uv >/dev/null 2>&1 || { echo "uv not installed (https://astral.sh/uv); ruff/black/mypy not run" >&2; exit 1; }
# black==26.12.0 is pinned in requirements-dev.txt; ruff/mypy pinned here
# (uv resolves them). PYTHONHASHSEED/LC_ALL set in lib.sh.
uvx --from ruff==0.16.4 ruff check tools tests
uvx --from black==26.12.0 black --check --quiet tools tests
uvx --with pyyaml --with jinja2 --with types-PyYAML --from mypy==2.1.0 mypy
pass "python clean"

echo "== render + xmllint =="
# Always run: render_check.py checks XML well-formedness via ElementTree even
# without xmllint, so a missing xmllint must not skip the whole render check.
"$PY" tests/render_check.py
pass "topology renders valid (xmllint + ElementTree)"

echo "== validate gate rejects bad enums/invariants =="
"$PY" tests/validate_check.py
pass "validate_check"

echo "== time handling =="
"$PY" tests/time_handling.py
pass "time handling (forced UTC, monotonic, cert expiry, knob validation)"

echo "== render install/agent configs =="
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT   # clean up even on early (set -e) exit
# Five independent renders into one shared tree: each pod (cluster flavour)
# writes disjoint cluster-named dirs (default -> clusters[$i].name, the rest
# name their own cluster), so they can run concurrently. Sequentially this
# section is ~40s of the ~65s gate: five ansible-playbook startups, each
# re-running validate.yml + topology render (CPU-bound, ~5-11s apiece).
# Errors are collected per job and surfaced via wait's exit status.
gen_pids=()
gen() { local spec="${1:-}"; if [[ -n "$spec" ]]; then
  ( cd ansible && "$AP" lifecycle/generate-configs.yml -e out_dir="$TMP" -e "$spec" >/dev/null )
else
  ( cd ansible && "$AP" lifecycle/generate-configs.yml -e out_dir="$TMP" >/dev/null )
fi; }
gen; gen_pids+=($!)
gen '{"clusters":[{"name":"ipichk","control_plane":3,"workers":0,"install_mode":"ipi"}]}'; gen_pids+=($!)
gen '{"clusters":[{"name":"upichk","control_plane":1,"workers":0,"install_mode":"upi"}]}'; gen_pids+=($!)
gen '{"clusters":[{"name":"upimn","control_plane":3,"workers":2,"install_mode":"upi","boot_via":"pxe"}]}'; gen_pids+=($!)
gen '{"clusters":[{"name":"discchk","control_plane":1,"workers":0,"disconnected":true}]}'; gen_pids+=($!)
failed=0
for pid in "${gen_pids[@]}"; do wait "$pid" || failed=1; done
[[ "$failed" -eq 0 ]] || { echo "FAIL: a generate-configs render failed" >&2; exit 1; }
"$PY" tests/parse_configs.py "$TMP"
pass "install/agent/ipi/upi configs parse"
rm -rf "$TMP"

echo "== examples drift =="
"$ROOT/scripts/check-examples.sh"
pass "docs/examples.md in sync"

echo
pass "lint complete"
