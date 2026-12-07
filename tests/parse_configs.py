#!/usr/bin/env python3
"""Parse every rendered config YAML under a directory (multi-doc / BMH aware).

    parse_configs.py <dir>

Finds *.yaml and *.yml at any depth (rendered cluster dirs nest manifests
under openshift/). Every non-empty document must be a mapping: a rendered
config that parses as a scalar/list/None is a template bug the old
parse-only check waved through (empty file, `controlPlane: [x]`, ...),
except a wholly-empty file, which is a legitimate conditional render
(e.g. cnv-migration-network.yaml with cnv_migration_network off) -- any
non-empty file whose documents are all empty/None is still a failure.
Exits non-zero on any failure.
"""

import sys
from pathlib import Path

import yaml


def main() -> None:
    if len(sys.argv) < 2:
        sys.exit(f"usage: {sys.argv[0]} <dir>")
    root = Path(sys.argv[1])
    if not root.is_dir():
        sys.exit(f"no such directory: {root}")
    files = sorted(p for p in root.rglob("*") if p.is_file() and p.suffix in (".yaml", ".yml"))
    if not files:
        sys.exit(f"no rendered config YAML under {root} (did the render produce nothing?)")
    failures: list[str] = []
    for f in files:
        text = f.read_text(encoding="utf-8")
        try:
            docs = list(yaml.safe_load_all(text))
        except yaml.YAMLError as e:
            failures.append(f"{f}: {e}")
            continue
        if not text.strip():
            continue  # legitimate conditional render (empty by design)
        if not docs or all(d is None for d in docs):
            failures.append(f"{f}: non-empty file renders no YAML document")
            continue
        for i, d in enumerate(docs):
            if d is None:
                continue  # trailing `---` from multi-doc templates
            if not isinstance(d, dict):
                failures.append(
                    f"{f} doc {i}: expected mapping, got {type(d).__name__}: {d!r:.120}"
                )
    if failures:
        for msg in failures:
            print(f"FAIL: {msg}", file=sys.stderr)
        sys.exit(1)
    print(f"parsed {len(files)} file(s) under {root}: all documents are mappings")


if __name__ == "__main__":
    main()
