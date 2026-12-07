#!/usr/bin/env python3
"""Offline checks for production time handling (no libvirt, no cluster).

Pins the defects fixed in this pass so they do not regress silently:

  * lib.sh / Makefile must FORCE TZ=UTC + LC_ALL=C.UTF-8 (an inherited
    America/New_York TZ previously survived ${TZ:-UTC}, breaking the
    reproducible-build claim on any host west/east of UTC).
  * approve-csrs.sh / bench-*.sh must reject non-numeric second knobs with a
    clear error instead of silently timing out instantly ($(( ))->0) or
    spinning on a failing `sleep`.
  * build-iso.sh must not use GNU-only `find -printf` to pick the newest ISO.
  * bootstrap.sh / mirror.sh must regenerate expired TLS certs (wall-clock
    -checkend), not reuse them forever.
  * memfill.py finite sleep must be a monotonic remaining-time wait.

Run: python3 tests/time_handling.py
"""

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FAILURES: list[str] = []


def check(label: str, cond: bool, detail: str = "") -> None:  # noqa: FBT001
    print(f"  {'ok' if cond else 'FAIL'}  {label}" + (f": {detail}" if detail and not cond else ""))
    if not cond:
        FAILURES.append(f"{label}: {detail}")


def read(rel: str) -> str:
    return (ROOT / rel).read_text(encoding="utf-8")


def main() -> None:
    lib = read("scripts/lib.sh")
    mk = read("Makefile")
    # Forced assignments, not ${VAR:-default} / ?= defaults.
    check("lib.sh forces TZ=UTC", 'export TZ="UTC"' in lib)
    check("lib.sh forces LC_ALL", 'export LC_ALL="C.UTF-8"' in lib)
    code_lines = "\n".join(line for line in lib.splitlines() if not line.lstrip().startswith("#"))
    check("lib.sh does not preserve inherited TZ", "${TZ:-UTC}" not in code_lines)
    check(
        "Makefile forces TZ=UTC",
        re.search(r"^export TZ\s*:=\s*UTC", mk, re.MULTILINE) is not None,
    )
    check(
        "Makefile forces LC_ALL",
        re.search(r"^export LC_ALL\s*:=\s*C\.UTF-8", mk, re.MULTILINE) is not None,
    )

    approve = read("scripts/approve-csrs.sh")
    check("approve-csrs validates CSR_TIMEOUT", "CSR_TIMEOUT must be" in approve)
    check("approve-csrs validates CSR_POLL", "CSR_POLL must be" in approve)
    check("approve-csrs has monotonic fallback", "time.monotonic()" in approve)
    check(
        "approve-csrs does not rely solely on /proc/uptime",
        "/proc/uptime" in approve and "monotonic" in approve,
    )

    for rel, knob in [
        ("scripts/bench/bench-memory.sh", "BENCH_SECS/KSM_SETTLE/SQUEEZE_PCT"),
        ("scripts/bench/bench-zram-demo.sh", "DEMO_MIB/HIGH_PCT/SETTLE/KSM_WAIT"),
    ]:
        src = read(rel)
        check(f"{rel} validates second knobs", knob in src and "=~ ^[0-9]+$" in src)

    iso = read("scripts/build/build-iso.sh")
    iso_code = "\n".join(line for line in iso.splitlines() if not line.lstrip().startswith("#"))
    check("build-iso avoids GNU find -printf", "-printf" not in iso_code)
    check("build-iso picks newest ISO portably", "ls -t" in iso)

    boot = read("scripts/bootstrap.sh")
    check("bootstrap regenerates expired sushy cert", "-checkend 86400" in boot)
    mirror = read("scripts/mirror.sh")
    check("mirror regenerates expired cert", "-checkend 0" in mirror)

    memfill = read("tools/memfill.py")
    check(
        "memfill finite wait is monotonic", "time.monotonic()" in memfill and "deadline" in memfill
    )

    # Behavioural: sourcing lib.sh under a foreign TZ must still yield UTC.
    probe = 'ROOT="$PWD"; source scripts/lib.sh; printf "%s %s" "$TZ" "$LC_ALL"'
    for tz in ("America/New_York", "Europe/Warsaw", ""):
        r = subprocess.run(  # noqa: S603  # repo-local bash, argv list, no shell; rc is the assertion
            ["/bin/bash", "-c", probe],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
            env={"PATH": "/usr/bin:/bin", "TZ": tz, "HOME": str(ROOT)},
        )
        check(
            f"lib.sh forces UTC under TZ={tz!r}",
            r.stdout.strip() == "UTC C.UTF-8",
            r.stdout + r.stderr,
        )

    # Behavioural: bad knobs fail fast (before any cluster/libvirt access).
    for script, env in [
        ("scripts/approve-csrs.sh", {"CSR_TIMEOUT": "abc"}),
        ("scripts/approve-csrs.sh", {"CSR_POLL": "1.5x"}),
        ("scripts/bench/bench-memory.sh", {"BENCH_SECS": "sixty"}),
        ("scripts/bench/bench-zram-demo.sh", {"SETTLE": "soon"}),
    ]:
        full_env = {"PATH": "/usr/bin:/bin", "HOME": str(ROOT), "TZ": "UTC"}
        full_env.update(env)
        r = subprocess.run(  # noqa: S603  # repo-local script, argv list, no shell; rc is the assertion
            [str(ROOT / script)],
            cwd=ROOT,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
            env=full_env,
        )
        check(
            f"{script} rejects {env}",
            r.returncode != 0 and "must be" in (r.stdout + r.stderr),
            f"rc={r.returncode} out={r.stdout!r} err={r.stderr!r}",
        )

    if FAILURES:
        print("\nFAIL:")
        for f in FAILURES:
            print(f"  - {f}")
        sys.exit(1)
    print("\ntime_handling: PASS")


if __name__ == "__main__":
    main()
