# System requirements

<sub>[Home](../README.md) · [Architecture](architecture.md) · **Requirements** · [IPI vs agent](ipi-vs-agent.md) · [Fidelity](fidelity.md) · [Disconnected](disconnected.md) · [Variables](variables.md) · [Examples](examples.md) · [Memory](memory-optimization.md) · [Virtualization](virtualization.md) · [Resilience](resilience.md) · [Cloud](cloud.md) · [Troubleshooting](troubleshooting.md) · [Threat model](THREAT_MODEL.md)</sub>

All nodes here are libvirt VMs on one KVM host, so "node sizing" is per-VM and
the host must fit the sum. The lab defaults are generous (16 vCPU, 32 GiB,
128 + 1024 GiB disk per node); the numbers below are the OpenShift minimums you
can drop to via per-cluster `memory_mib` / `vcpus` / `disks` overrides. The
shipped default `cluster0` overrides sizing per role (see
`ansible/group_vars/all.yml`); the table below uses the global defaults.

Status: current. Last verified against `ansible/group_vars/all.yml` +
`scripts/check-prereqs.sh`: 2026-12-07. Acceptance check: `make check` passes
every hard requirement; per-cluster constraints are enforced by
`ansible/tasks/validate.yml` before any libvirt resource is created.

## Per-node minimums (OpenShift)

| Role | vCPU | RAM | Disk | Notes |
|------|------|-----|------|-------|
| SNO (single node) | 8 | 16 GiB | 120 GiB | runs control plane + workload on one node |
| Control plane (3-node) | 4 | 16 GiB | 100 GiB | 8 vCPU recommended |
| Worker / infra | 2 | 8 GiB | 100 GiB | size to workload |
| Bootstrap (transient) | 4 | 16 GiB | 100 GiB | exists only during install |

Lab default per node (`default_memory_mib` / `default_vcpus` / `default_disks`):
**16 vCPU, 32 GiB, 128 GiB (boot) + 1024 GiB (storage)**, thin-provisioned
qcow2, so disk is allocated on use. Workers + schedulable masters use
`worker_disks` (adds a 512 GiB `sdc`); the shipped `cluster0` sets
`master_memory_mib` / `worker_memory_mib` and `master_vcpus` / `worker_vcpus`.

## Host sizing by mode

The host needs roughly the sum of the VMs that run at once, plus a few GiB for
the host OS, libvirt, and sushy.

| Mode | VMs at peak | RAM (lab default) | RAM (minimums) |
|------|-------------|-------------------|----------------|
| SNO (`control_plane: 1`, `workers: 0`) | 1 node | ~34 GiB | ~18 GiB |
| Agent 3-node | 3 nodes (bootstrap runs on the rendezvous node, no extra VM) | ~98 GiB | ~52 GiB |
| IPI 3-node | 3 nodes + 1 bootstrap VM on the host | ~114 GiB | ~68 GiB |
| Workers (e.g. `control_plane: 3`, `workers: 2`) | 3 masters + N workers | + ~32 GiB/worker | + ~10 GiB/worker |

Total nodes = `control_plane` (1 or 3) + `workers`. With workers present,
masters are not schedulable unless `masters_schedulable: true`.

vCPU is oversubscribable (KVM time-slices), so total vCPU can exceed host cores;
RAM and disk cannot. `scripts/check-prereqs.sh` reports host RAM and free space in
the image pool.

**Memory tuning (KSM):** the nodes boot the same RHCOS image, so most of their
RAM is identical. Kernel Samepage Merging dedups it across VMs and reclaims
several GiB per cluster (qemu marks guest RAM mergeable by default). Enable it on
the host: `sudo systemctl enable --now ksmtuned` (or one-off `echo 1 | sudo tee
/sys/kernel/mm/ksm/run`); `make check` warns when it is off. Measured savings:
`echo "$(( $(cat /sys/kernel/mm/ksm/pages_sharing) * 4 / 1024 )) MiB"`.

Storage: each node has a 128 GiB boot disk and a 1024 GiB data disk (for ODF /
LSO on the storage network); workers + schedulable masters add a 512 GiB
disk (`worker_disks`). Thin-provisioned, but plan real headroom in
`/var/lib/libvirt/images` for what actually gets written.

## Host software

Host: **Linux x86_64 with systemd** (domain XML, OVMF paths and the RHCOS
release image are x86_64-only). No macOS/Windows/ARM host support.

* libvirt + qemu-kvm, hardware virtualization (`/dev/kvm`)
* OVMF (UEFI) firmware, auto-detected across distros
* NetworkManager with the dnsmasq plugin (or systemd-resolved) for split-DNS
* `nmstate` (provides `nmstatectl`), required to build an agent ISO with static /
  bonded networking; not pip-installable, use the distro/AUR package
* Python 3.12 (pinned in `.python-version`; `uv venv --python 3.12`) + [`uv`](https://astral.sh/uv); `curl`, `jq`, `tar`, `openssl`; Python deps pinned in `requirements.txt` / `requirements-dev.txt`
* `ansible-core` + the `community.libvirt` / `community.general` / `kubernetes.core`
  / `community.docker` collections (pinned in `ansible/requirements.yml`), with the
  `libvirt-python` / `kubernetes` / `docker` python libs the collections import,
  plus `sushy-tools` + `lxml` for the Redfish emulator (all pinned in
  `requirements.txt`, installed into the venv by bootstrap)
* `docker` or `podman` for the host appliances (HAProxy, NFS-Ganesha, FRR, mirror);
  podman needs its socket (`systemctl --user enable --now podman.socket`)
* `openshift-install` (self-contained, fetched by bootstrap)
* Optional, docs only: `pandoc`, `mmdc`, `chromium`

Run `make check` (`scripts/check-prereqs.sh`) to validate the hard requirements
above; WARN items (KSM/zram/hook, `nmstatectl`, collections, `oc`/`kubectl`,
docs PDF tools) are optional or context-dependent and do not fail the check.
It does not probe `podman.socket` activity beyond warning, nor the venv's
`sushy-tools` / `lxml` imports.
