#!/usr/bin/env python3
"""Offline topology/template validation. No libvirt required.

Renders the topology + network/domain templates for several cluster shapes
(default/SNO, HA, HA+workers, schedulable masters, multi-node UPI/PXE, IPI,
day-2 workers) and asserts:
  * all generated XML is well-formed (ElementTree always; xmllint too when present)
  * subnets, bridge names, MACs, UUIDs and node IPs are globally unique
  * each node has sum(nic_layout NIC counts) interfaces (bootstrap: machine NIC only)
  * OOB role gets no guest NIC; the spec-correct bootstrap node exists iff multi-node UPI
  * DHCP reservations match the node IP/MAC they reserve for (no orphans)
  * VIPs and rendezvous IP are where the mode requires: SNO collapses onto the
    node IP, multi-node UPI points at the host HAProxy (gateway), otherwise the
    baremetal VIPs are distinct and collide with no node/gateway/DHCP address
  * rendered sched/pxe/static_iso flags match the input cluster spec, so the
    NIC-count expectation comes from the spec, not from the template output
Run: python3 tests/render_check.py
"""

import ipaddress
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

import yaml
from jinja2 import Environment, FileSystemLoader

ROOT = Path(__file__).resolve().parent.parent
ANS = ROOT / "ansible"
HAVE_XMLLINT = shutil.which("xmllint")

Cluster = dict[str, Any]

failures: list[str] = []


def xml_document(xml: str, label: str) -> None:
    """Well-formedness check that never silently skips: ET always, xmllint if present."""
    try:
        # Input is this repo's own rendered templates, never external data;
        # xmllint below is the independent second parser.
        ET.fromstring(xml)  # noqa: S314
    except ET.ParseError as e:
        failures.append(f"{label}: malformed XML: {e}")
        return
    if HAVE_XMLLINT:
        p = subprocess.run(  # noqa: S603  # xmllint resolved via shutil.which, argv list, no shell
            [HAVE_XMLLINT, "--noout", "-"], input=xml.encode(), capture_output=True, check=False
        )
        if p.returncode != 0:
            failures.append(f"{label}: {p.stderr.decode().strip()}")


def check(env: Environment, base: dict[str, Any], label: str, clusters: list[Cluster]) -> None:
    v = dict(base)
    v["clusters"] = clusters
    topo = yaml.safe_load(env.get_template("topology.yml.j2").render(**v))
    nt = env.get_template("libvirt/network.xml.j2")
    dt = env.get_template("libvirt/domain.xml.j2")
    if not topo:
        failures.append(f"{label}: topology rendered no clusters (vacuous pass)")
        return
    inputs = {c["name"]: c for c in clusters}
    subs: set[str] = set()
    brs: set[str] = set()
    macs: set[str] = set()
    uuids: set[str] = set()
    ips: set[str] = set()

    def attaches(b: dict[str, Any], role: str, *, sched: bool) -> bool:
        """Role-aware NIC layout, matching topology.yml.j2 and the nmstate template."""
        roles = b.get("roles")
        return roles is None or role in roles or (role == "master" and sched and "worker" in roles)

    def expected_nics(role: str, *, sched: bool) -> int:
        if role == "bootstrap":
            return 1  # transient UPI bootstrap: machine NIC only (see topology.yml.j2)
        return sum(b["nics"] for b in base["nic_layout"] if attaches(b, role, sched=sched))

    def expected_sched(c_in: Cluster) -> bool:
        """Spec from group_vars/all.yml: auto = schedulable only with zero workers."""
        raw = c_in.get("masters_schedulable", base.get("masters_schedulable", "auto"))
        if raw is True or str(raw) in ("true", "True"):
            return True
        if raw is False or str(raw) in ("false", "False"):
            return False
        return int(c_in.get("workers", 0)) == 0

    for c in topo:
        c_in = inputs.get(c["name"], {})
        sched = expected_sched(c_in)
        if c["masters_schedulable"] != sched:
            failures.append(
                f"{c['name']}: masters_schedulable={c['masters_schedulable']}, expected {sched}"
            )
        mode = c_in.get("install_mode", base.get("install_mode"))
        if c["mode"] != mode:
            failures.append(f"{c['name']}: mode={c['mode']}, expected {mode}")
        exp_pxe = mode == "upi" and c_in.get("boot_via", base.get("boot_via")) == "pxe"
        if c["pxe"] != exp_pxe:
            failures.append(f"{c['name']}: pxe={c['pxe']}, expected {exp_pxe}")
        exp_iso = mode == "agent" and c_in.get("boot_via", base.get("boot_via")) == "iso"
        if c["static_iso"] != exp_iso:
            failures.append(f"{c['name']}: static_iso={c['static_iso']}, expected {exp_iso}")

        net_names = {net["name"] for net in c["networks"]}
        reservations: dict[str, tuple[str, str]] = {}
        for net in c["networks"]:
            if net.get("gateway"):
                s = net["gateway"].rsplit(".", 1)[0]
                if s in subs:
                    failures.append(f"dup subnet {s}")
                subs.add(s)
            if net["bridge"] in brs:
                failures.append(f"dup bridge {net['bridge']}")
            brs.add(net["bridge"])
            for r in net.get("reservations") or []:
                if r["name"] in reservations:
                    failures.append(f"dup reservation name {r['name']}")
                reservations[r["name"]] = (r["ip"], r["mac"])
            xml_document(nt.render(net=net, **v), f"net {net['name']}")

        all_nodes = list(c["nodes"]) + list(c.get("day2_workers") or [])
        if not all_nodes:
            failures.append(f"{c['name']}: no nodes rendered")
        bootstraps = [n for n in all_nodes if n["role"] == "bootstrap"]
        exp_boot = 1 if mode == "upi" and not c["sno"] else 0
        if len(bootstraps) != exp_boot:
            failures.append(
                f"{c['name']}: {len(bootstraps)} bootstrap node(s), expected {exp_boot} "
                f"(mode={mode}, sno={c['sno']})"
            )
        masters = [n for n in all_nodes if n["role"] == "master"]
        if c["control_plane_replicas"] != len(masters):
            failures.append(
                f"{c['name']}: control_plane_replicas={c['control_plane_replicas']}, "
                f"rendered {len(masters)} master(s) in nodes+day2"
            )
        install_workers = [n for n in c["nodes"] if n["role"] == "worker"]
        if c["worker_replicas"] != len(install_workers):
            failures.append(
                f"{c['name']}: worker_replicas={c['worker_replicas']}, "
                f"rendered {len(install_workers)} worker(s) in nodes"
            )

        machine_net = next((n for n in c["networks"] if n["name"] == c["machine_net"]), None)
        if machine_net is None:
            failures.append(f"{c['name']}: machine net {c['machine_net']} not in networks")
            continue
        cidr = ipaddress.IPv4Network(c["machine_cidr"])
        gateway = c["machine_gateway"]
        if machine_net.get("gateway") != gateway:
            failures.append(
                f"{c['name']}: machine gateway {machine_net.get('gateway')}, expected {gateway}"
            )
        dhcp_lo = dhcp_hi = None
        if machine_net.get("dhcp_start") and machine_net.get("dhcp_end"):
            dhcp_lo = ipaddress.IPv4Address(str(machine_net["dhcp_start"]))
            dhcp_hi = ipaddress.IPv4Address(str(machine_net["dhcp_end"]))

        def in_dhcp(
            addr: str,
            lo: ipaddress.IPv4Address | None = dhcp_lo,
            hi: ipaddress.IPv4Address | None = dhcp_hi,
        ) -> bool:
            return lo is not None and hi is not None and lo <= ipaddress.IPv4Address(addr) <= hi

        for vip_field in ("api_vip", "ingress_vip"):
            vip = str(c[vip_field])
            if ipaddress.IPv4Address(vip) not in cidr:
                failures.append(f"{c['name']}: {vip_field} {vip} outside {c['machine_cidr']}")
            if in_dhcp(vip):
                failures.append(f"{c['name']}: {vip_field} {vip} inside dynamic DHCP range")
        if c["sno"]:
            sole = masters[0]["ip"] if masters else None
            if not (c["api_vip"] == c["ingress_vip"] == sole):
                failures.append(
                    f"{c['name']}: SNO api/ingress VIPs {c['api_vip']}/{c['ingress_vip']}, "
                    f"expected both == sole node {sole}"
                )
        elif mode == "upi":
            if not (c["api_vip"] == c["ingress_vip"] == gateway):
                failures.append(
                    f"{c['name']}: multi-node UPI VIPs {c['api_vip']}/{c['ingress_vip']}, "
                    f"expected both == host HAProxy gateway {gateway}"
                )
        else:
            if c["api_vip"] == c["ingress_vip"]:
                failures.append(f"{c['name']}: api/ingress VIPs both {c['api_vip']} (must differ)")
            failures.extend(
                f"{c['name']}: {vip_field} {c[vip_field]} == gateway {gateway}"
                for vip_field in ("api_vip", "ingress_vip")
                if c[vip_field] == gateway
            )
        if masters and c["rendezvous_ip"] != masters[0]["ip"]:
            failures.append(
                f"{c['name']}: rendezvous_ip {c['rendezvous_ip']}, "
                f"expected first master {masters[0]['ip']}"
            )

        node_names = {n["fullname"] for n in all_nodes}
        failures.extend(
            f"{c['name']}: orphan DHCP reservation {rname} (no such node)"
            for rname in reservations
            if rname not in node_names
        )

        for node in all_nodes:
            if node["uuid"] in uuids:
                failures.append(f"dup uuid {node['uuid']}")
            uuids.add(str(node["uuid"]))
            if str(node["uuid"]) not in str(node.get("bmc_address", "")):
                failures.append(f"{node['fullname']}: bmc_address lacks uuid {node['uuid']}")
            ip = str(node["ip"])
            if ip in ips:
                failures.append(f"dup node ip {ip}")
            ips.add(ip)
            if ipaddress.IPv4Address(ip) not in cidr:
                failures.append(f"{node['fullname']}: ip {ip} outside {c['machine_cidr']}")
            if ip == gateway:
                failures.append(f"{node['fullname']}: ip {ip} == gateway")
            if in_dhcp(ip):
                failures.append(f"{node['fullname']}: ip {ip} inside dynamic DHCP range")
            if not c["sno"] and mode != "upi" and ip in (str(c["api_vip"]), str(c["ingress_vip"])):
                failures.append(f"{node['fullname']}: ip {ip} collides with a VIP")
            if node["addresses"].get("machine") not in (None, ip):
                failures.append(
                    f"{node['fullname']}: addresses.machine "
                    f"{node['addresses']['machine']} != ip {ip}"
                )
            res = reservations.get(node["fullname"])
            if res is not None and res != (ip, str(node["mac"])):
                failures.append(
                    f"{node['fullname']}: reservation {res}, expected {(ip, node['mac'])}"
                )

            ifaces = node["interfaces"]
            exp = expected_nics(node["role"], sched=sched)
            if len(ifaces) != exp:
                failures.append(
                    f"{node['fullname']} ({node['role']}): {len(ifaces)} NICs, expected {exp}"
                )
            devs = [i["devname"] for i in ifaces]
            if devs != [f"eth{k}" for k in range(len(ifaces))]:
                failures.append(
                    f"{node['fullname']}: devnames {devs}, expected eth0..eth{len(ifaces) - 1}"
                )
            if ifaces and str(ifaces[0]["mac"]) != str(node["mac"]):
                failures.append(
                    f"{node['fullname']}: first NIC mac {ifaces[0]['mac']} "
                    f"!= node mac {node['mac']}"
                )
            attaches_to = [i["attach"] for i in ifaces]
            if c["machine_net"] not in attaches_to:
                failures.append(f"{node['fullname']}: no NIC on machine net {c['machine_net']}")
            if node["role"] == "bootstrap" and attaches_to != [c["machine_net"]]:
                failures.append(
                    f"{node['fullname']}: bootstrap attaches {attaches_to}, expected machine only"
                )
            for nic in ifaces:
                if nic["mac"] in macs:
                    failures.append(f"dup mac {nic['mac']}")
                macs.add(nic["mac"])
                if nic["attach"].endswith("-oob"):
                    failures.append(f"{node['fullname']}: NIC attached to OOB LAN")
                if nic["attach"] not in net_names:
                    failures.append(
                        f"{node['fullname']}: NIC attached to unknown net {nic['attach']}"
                    )
            xml_document(dt.render(cluster=c, node=node, **v), f"dom {node['fullname']}")
    print(f"  {label}: {len(topo)} cluster(s), {len(subs)} subnets, {len(macs)} MACs checked")


def main() -> None:
    env = Environment(loader=FileSystemLoader(ANS / "templates"), autoescape=True)
    with (ANS / "group_vars" / "all.yml").open(encoding="utf-8") as fh:
        base = yaml.safe_load(fh)
    # Match real lifecycle playbooks (playbook_dir = ansible/lifecycle).
    base["playbook_dir"] = str(ANS / "lifecycle")
    base["repo_root"] = str(ROOT)

    check(env, base, "default", base["clusters"])
    check(
        env,
        base,
        "multi-3node+SNO",
        [
            {"name": "c0", "control_plane": 3, "workers": 0, "subnet_index": 0},
            {"name": "c1", "control_plane": 1, "workers": 0, "subnet_index": 1},
        ],
    )
    # Non-schedulable masters + workers: exercises role-aware bond1 filtering.
    check(
        env,
        base,
        "ha+workers",
        [
            {"name": "ha", "control_plane": 3, "workers": 2, "subnet_index": 0},
        ],
    )
    # Same shape but schedulable masters: masters must gain the worker bond1 NICs.
    check(
        env,
        base,
        "sched-masters+workers",
        [
            {
                "name": "sched",
                "control_plane": 3,
                "workers": 2,
                "masters_schedulable": True,
                "subnet_index": 0,
            },
        ],
    )
    # Multi-node UPI/PXE: transient bootstrap node, VIPs on the host HAProxy.
    check(
        env,
        base,
        "upi-pxe-multi",
        [
            {
                "name": "upimn",
                "control_plane": 3,
                "workers": 2,
                "install_mode": "upi",
                "boot_via": "pxe",
                "subnet_index": 0,
            },
        ],
    )
    # Single-node UPI: no bootstrap node, VIPs collapse onto the node.
    check(
        env,
        base,
        "upi-sno",
        [
            {
                "name": "usno",
                "control_plane": 1,
                "workers": 0,
                "install_mode": "upi",
                "subnet_index": 0,
            },
        ],
    )
    check(
        env,
        base,
        "ipi-ha",
        [
            {
                "name": "ipi0",
                "control_plane": 3,
                "workers": 2,
                "install_mode": "ipi",
                "subnet_index": 0,
            },
        ],
    )
    # Day-2 workers joining an HA cluster (masters auto-schedulable: no install workers).
    check(
        env,
        base,
        "ha+day2",
        [
            {"name": "dc", "control_plane": 3, "workers": 0, "day2_workers": 2, "subnet_index": 0},
        ],
    )

    if failures:
        print("\nFAIL:")
        for f in failures:
            print("  -", f)
        sys.exit(1)
    print("\nrender_check: PASS")


if __name__ == "__main__":
    main()
