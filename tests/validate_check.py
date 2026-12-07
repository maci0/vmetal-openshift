#!/usr/bin/env python3
"""Offline checks that validate.yml rejects unguarded enum/invariant values.

These pin the design-review fixes: values that previously rendered silently
(wrong provisioning mode, typo'd network kind, bad disk_bus, ...) must fail
the shared validate gate that every lifecycle playbook imports.

Run: python3 tests/validate_check.py   (needs ansible-playbook on PATH)
"""

import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ANS = ROOT / "ansible"

NETWORK_KIND_TYPO = {
    "networks": {
        "machine": {"cidr": "10.{c}.0.0/24", "kind": "nattypo", "dns": True},
        "oob": {"cidr": "172.16.{c}.0/24", "kind": "isolated"},
        "provisioning": {"cidr": "172.22.{c}.0/24", "kind": "vlan"},
        "trunk": {"kind": "l2", "mtu": 9000},
        "storage": {"cidr": "10.{c}.10.0/24", "kind": "vlan", "mtu": 9000},
        "migration": {"cidr": "10.{c}.20.0/24", "kind": "vlan", "mtu": 9000},
    }
}


def cluster(**kw: object) -> dict[str, object]:
    base: dict[str, object] = {"name": "c0", "workers": 0}
    base.update(kw)
    return base


CASES: list[tuple[str, dict[str, object], bool]] = [
    # (label, extra vars, should_pass)
    (
        "provisioning typo",
        {
            "clusters": [
                cluster(
                    control_plane=3,
                    install_mode="ipi",
                    provisioning_network_mode="MANAGED",
                )
            ]
        },
        False,
    ),
    (
        "provisioning Managed",
        {
            "clusters": [
                cluster(
                    control_plane=3,
                    install_mode="ipi",
                    provisioning_network_mode="Managed",
                )
            ]
        },
        True,
    ),
    (
        "global sched typo",
        {
            "clusters": [cluster(control_plane=3, workers=2)],
            "masters_schedulable": "yes-please",
        },
        False,
    ),
    (
        "disk_bus typo",
        {
            "clusters": [cluster(control_plane=1)],
            "disk_bus": "nvme-typo",
        },
        False,
    ),
    (
        "disk target mismatch",
        {
            "clusters": [
                cluster(
                    control_plane=1,
                    disks=[
                        {
                            "suffix": "disk0",
                            "capacity_gib": 128,
                            "target": "vda",
                        }
                    ],
                )
            ]
        },
        False,
    ),
    (
        "bond mode typo",
        {
            "clusters": [cluster(control_plane=1)],
            "default_bond_mode": "active-backupp",
        },
        False,
    ),
    (
        "network kind typo",
        {"clusters": [cluster(control_plane=1)], **NETWORK_KIND_TYPO},
        False,
    ),
    ("default config", {}, True),
]


def main() -> None:
    if shutil.which("ansible-playbook") is None:
        print("SKIP: ansible-playbook not on PATH")
        return
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as td:
        out = str(Path(td) / "topo.json")
        for label, extra, should_pass in CASES:
            args = [
                "ansible-playbook",
                "lifecycle/dump-topology.yml",
                "-e",
                f"out={out}",
            ]
            if extra:
                args += ["-e", json.dumps(extra)]
            r = subprocess.run(  # noqa: S603  # fixed ansible-playbook argv list, no shell; rc is the assertion
                args, cwd=ANS, capture_output=True, text=True, timeout=120, check=False
            )
            ok = r.returncode == 0
            status = "pass" if ok == should_pass else "MISMATCH"
            got = "accepted" if ok else "rejected"
            want = "accepted" if should_pass else "rejected"
            print(f"  {label}: {got} (expected {want}) {status}")
            if ok != should_pass:
                failures.append(label)
    if failures:
        print(f"\nvalidate_check: FAIL ({', '.join(failures)})")
        sys.exit(1)
    print("\nvalidate_check: PASS")


if __name__ == "__main__":
    main()
