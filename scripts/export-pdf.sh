#!/usr/bin/env bash
# Export a Markdown doc (with mermaid diagrams) to PDF.
# Renders mermaid blocks to PNG (mmdc), inlines them, then markdown -> HTML
# (pandoc) -> PDF (headless chromium).
#
#   scripts/export-pdf.sh                         # docs/architecture.md -> docs/architecture.pdf
#   scripts/export-pdf.sh README.md out.pdf
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"
SRC="${1:-$ROOT/docs/architecture.md}"
OUT="${2:-${SRC%.md}.pdf}"

need() { command -v "$1" >/dev/null 2>&1 || die "missing: $1 ($2)"; }
need pandoc "dnf/apt install pandoc"
MMDC="$(command -v mmdc || echo "bunx @mermaid-js/mermaid-cli@12.2.0")"
CHROME="$(command -v chromium || command -v chromium-browser || command -v google-chrome || true)"
[[ -n "$CHROME" ]] || die "missing: chromium/chrome"
[[ -f "$SRC" ]] || die "no such file: $SRC"

resolve_python
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# 1. Render mermaid blocks to PNG and rewrite them as image links.
MMDC="$MMDC" "$PY" "$ROOT/tools/render_md_mermaid.py" "$SRC" "$WORK"

# 2. Markdown -> standalone HTML (images inlined).
cat >"$WORK/style.css" <<'CSS'
body{font-family:system-ui,"Segoe UI",Helvetica,Arial,sans-serif;max-width:46rem;
  margin:2rem auto;line-height:1.55;color:#1f2937}
h1,h2,h3{color:#111827;border-bottom:1px solid #e5e7eb;padding-bottom:.2em}
code{background:#f3f4f6;padding:.1em .35em;border-radius:4px;font-size:.9em}
pre{background:#f8fafc;padding:1rem;border-radius:8px;overflow:auto;border:1px solid #e5e7eb}
pre code{background:none;padding:0}
table{border-collapse:collapse;width:100%;margin:1em 0}
th,td{border:1px solid #d1d5db;padding:.4rem .6rem;text-align:left}
th{background:#f3f4f6}
img{max-width:100%;display:block;margin:1.2em auto}
blockquote{border-left:4px solid #f59e0b;margin:1em 0;padding:.2em 1em;background:#fffbeb;color:#92400e}
CSS

# --embed-resources is newer pandoc; fall back to --self-contained.
EMBED="--embed-resources"
grep -q -- '--embed-resources' < <(pandoc --help 2>/dev/null) || EMBED="--self-contained"
pandoc "$WORK/patched.md" -o "$WORK/doc.html" --standalone $EMBED \
  --resource-path="$(dirname "$SRC"):$ROOT" \
  --css "$WORK/style.css" --metadata title="$(basename "${SRC%.md}")"

# 3. HTML -> PDF (headless chromium).
"$CHROME" --headless --no-sandbox --disable-gpu --no-pdf-header-footer \
  --print-to-pdf="$OUT" "file://$WORK/doc.html" >/dev/null 2>&1 \
  || "$CHROME" --headless=new --no-sandbox --disable-gpu \
       --print-to-pdf="$OUT" "file://$WORK/doc.html" >/dev/null 2>&1

echo "Wrote $OUT"
