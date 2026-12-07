# Threat model: vmetal-openshift

<sub>[Home](../README.md) · [Architecture](architecture.md) · [Requirements](requirements.md) · [IPI vs agent](ipi-vs-agent.md) · [Fidelity](fidelity.md) · [Disconnected](disconnected.md) · [Variables](variables.md) · [Examples](examples.md) · [Memory](memory-optimization.md) · [Virtualization](virtualization.md) · [Resilience](resilience.md) · [Cloud](cloud.md) · [Troubleshooting](troubleshooting.md) · **Threat model**</sub>

Living model for a single-host KVM lab that emulates baremetal OpenShift.
Every entry point, boundary, and mitigation below carries a file reference so
the next pass can re-verify it against code. Last reviewed: 2026-12-07
(matches `HEAD` at time of writing; re-check entry points after any change to
`Makefile`, `scripts/lib.sh`, `ansible/appliances/`, or `ansible/lifecycle/sushy.yml`).

Scope rule: this document records threats and gaps. It does not fix them.
It does not claim mitigations the code does not implement, and no owner
or review cadence is named; none exists in the repo yet.
Point fixes belong to sec-review; this model is what aims that review.

## Risk-ranked summary

This is a lab, not a production service. Nothing here is designed to face the
internet, and the strongest controls are host-local: loopback binds, `0600`
secret files, and validating the operator's own config. The gaps below matter
in proportion to how far the lab has drifted from "one trusted operator, one
host, nets stay internal". Each item names the drift that makes it live.

| # | Threat (boundary) | Exploitability / impact | Evidence |
|---|-------------------|-------------------------|----------|
| 1 | Unauthenticated Redfish BMC on `0.0.0.0:8000`: power + virtual-media control of every node VM, no auth enforced by sushy | High if any non-loopback path reaches it; impact = full node control / reimage | `ansible/templates/sushy/sushy-emulator.service.j2:10-15` binds `0.0.0.0`; `ansible/group_vars/all.yml:114-121` ("sushy runs without auth by default"); BMC URLs use machine gateway `ansible/templates/topology.yml.j2:42-46,173` so in-cluster metal3 can reach it by design |
| 2 | Plain-HTTP boot chain: discovery ISO, PXE/iPXE kernel + ignition, served unauthenticated; PXE mode binds gateway/`0.0.0.0`, ignition carries secrets | High on any shared L2; impact = node takeover at boot, secret disclosure | `scripts/lib.sh:107-118` (`http.server`, no auth); `scripts/install-upi.sh:62` binds `${GW:-0.0.0.0}`; `scripts/build/build-pxe.sh:108-121` writes `http://` ignition/kernel URLs into `boot.ipxe`, MAC selects role ignition; `ansible/templates/sushy/sushy-emulator.conf.j2:21-22` (`VMEDIA_VERIFY_SSL = False`) |
| 3 | TLS verification disabled on every in-lab hop: Redfish clients, BMH `disableCertificateVerification`, mirror push | Medium; impact = MITM impersonation of BMC/registry on the internal nets | `ansible/lifecycle/bmc.yml:136,154,170,185,219` (`validate_certs: false`); `ansible/templates/install/baremetalhosts.yaml.j2:35`; `ansible/day2/adopt.yml` (same patch); `scripts/mirror.sh:115,129` (`--dest-tls-verify=false`, `--insecure`); curl probes `scripts/install.sh:44`, `scripts/mirror.sh:98` |
| 4 | Privileged host appliances + unauthenticated services: FRR and NFS-Ganesha run `privileged: true` + host network; NFS exports `*(rw,...,no_root_squash)`; mirror registry `0.0.0.0:5000` with no registry auth | Medium-high; impact = host-root-equivalent container escape surface, unauthenticated data export, BGP route injection into host kernel | `ansible/appliances/metallb-bgp.yml:97-107`; `ansible/appliances/nfs.yml:61-77`; `ansible/templates/frr/frr.conf.j2:11-13` (dynamic BGP listen, no MD5/peering auth); `scripts/mirror.sh:90` binds `0.0.0.0` |
| 5 | Shared, static BMC credential: one `admin`/`password` for every node of every cluster, committed in `group_vars`, rendered into `0600` configs and in-cluster Secrets | Medium; impact = any holder operates every BMC (where auth is ever enabled) | `ansible/group_vars/all.yml:120-121`; `ansible/templates/topology.yml.j2:94`; `ansible/templates/install/baremetalhosts.yaml.j2:13-18` |
| 6 | Bootstrap downloads without integrity check: installer/`oc`/`coreos-installer`/`oc-mirror` tarballs extracted/executed as-is (containers now digest-pinned; tarballs still unverified) | Medium; impact = supply-chain code exec on the operator host (`sudo` for libvirt) | `scripts/bootstrap.sh:56,72,83-96` (curl + tar, no checksum/signature); `scripts/build/build-pxe.sh:26` (`fedora:42@sha256:…` digest-pinned); contrast pinned `quay.io/frrouting/frr:10.4.4` in `ansible/appliances/metallb-bgp.yml:18` |
| 7 | Blanket CSR auto-approval during UPI install: every Pending CSR approved, no requester/subject check | Medium (time-boxed install window); impact = rogue kubelet cert / cluster membership | `scripts/approve-csrs.sh:39-45` approves all Pending; launched by `scripts/install-upi.sh:81-85` |
| 8 | Machine network NATs to the host LAN by default: guest egress reaches LAN/internet unless operator flips to `isolated` | Low-medium; impact = compromised/rogue guest pivots outward; "air gap" is opt-in, not default | `ansible/group_vars/all.yml:39` (`kind: nat`); `ansible/templates/libvirt/network.xml.j2:2-8` (NAT forward); `docs/disconnected.md:116-124` says flip to `isolated` manually |
| 9 | Secrets at rest on the operator host, plaintext: `pull-secret.json`, `certs/*-key.pem`, `clusters/*/auth/` (kubeconfig + kubeadmin), `topology.json` | Low (requires local/host compromise first); impact = full cluster + registry entitlement | `.gitignore:2-26` excludes them from git; `ansible/lifecycle/generate-configs.yml:51,63,97,194` renders secret-bearing configs `0600`; `ansible/lifecycle/dump-topology.yml:19` is `0600`; but `scripts/creds.sh:29` prints kubeadmin password to stdout |
| 10 | Cluster tenant escape via privileged pod security contexts: LVMS/NFS namespaces enforce `pod-security.kubernetes.io/enforce: privileged`; NFS provisioner runs a `:latest` image | Medium; impact = workload code starts near-host-privileged inside the cluster | `ansible/templates/install/lvms-operator.yaml.j2:10-11`; `ansible/appliances/nfs.yml:78-88`, `ansible/appliances/nfs.yml:19` |
| 11 | VM VNC graphics exposed with no password: `port="-1" autoport="yes"` in domain template | Low-medium; impact = unauthenticated console access to any node VM | `ansible/templates/libvirt/domain.xml.j2:90` |

No risk ranking beyond this table, owner, or review cadence is invented here.
Those are organizational decisions; the repo currently names none (see
"Response readiness").

## What this is (and is not)

A data-driven Ansible + shell lab. One operator runs `make` on one Linux host.
Ansible renders libvirt networks/VMs, OpenShift install configs, and host
containers from one topology (`ansible/templates/topology.yml.j2`,
`ansible/group_vars/all.yml`). There is no multi-user service, no SaaS control
plane, and no tenant isolation in this repo: every cluster defined on the host
runs as KVM guests under the same libvirt daemon, reachable from the same
operator shell. `docs/cloud.md:104-109` assumes the cloud case stays internal
(gateway VM, SSH-only inbound) — only true while the operator keeps it so.

Not in scope as separate findings (owned elsewhere): individual code
vulnerabilities (sec-review), endpoint authorization (authz-review), CVE
inventory of the pinned/downloaded binaries (deps-review). This model records
them as threats with locations so those reviews can be aimed.

## Attack surface inventory

### Entry points (present in code)

Network listeners:

| Entry point | Bind / reachability | Reference |
|-------------|---------------------|-----------|
| sushy Redfish BMC (power, boot, virtual media → libvirt) | `0.0.0.0:8000` TLS, no auth enforced | `ansible/templates/sushy/sushy-emulator.service.j2`; `ansible/lifecycle/sushy.yml:68` |
| HTTP artifact server (discovery/UPI ISO) | `127.0.0.1:8099` default (loopback, host-fetched) | `scripts/lib.sh:114-118`; `scripts/install.sh:47-50`; `Makefile:121-124` (`serve-iso`, `HTTP_BIND` override) |
| HTTP artifact server (PXE) | machine gateway, fallback `0.0.0.0:8099` | `scripts/install-upi.sh:62`; `scripts/build/build-pxe.sh` (`boot.ipxe` URLs) |
| libvirt dnsmasq DHCP/DNS/TFTP per network | internal bridges; PXE: `dhcp-boot` → `http://<gw>:8099/boot.ipxe`, TFTP root `build/tftp` | `ansible/templates/libvirt/network.xml.j2:15-17`; `ansible/templates/topology.yml.j2:139` |
| Mirror registry (`registry:2`) | `0.0.0.0:5000` TLS, no registry auth set | `scripts/mirror.sh:86-95` |
| Host HAProxy (UPI external LB) | host net, `*:6443`, `*:22623`, `*:80`, `*:443` | `ansible/appliances/haproxy.yml:45-54`; `ansible/templates/install/haproxy.cfg.j2:23-50` |
| NFS-Ganesha | host net `:2049`, export `*(rw,...,no_root_squash)` | `ansible/appliances/nfs.yml:69-77` |
| FRR/zebra BGP peer | host net, dynamic listen on machine CIDR, eBGP no policy/auth | `ansible/appliances/metallb-bgp.yml:97-107`; `ansible/templates/frr/frr.conf.j2:11-13` |
| VM VNC graphics | `port="-1" autoport="yes"`, no password in template (libvirt default listen) | `ansible/templates/libvirt/domain.xml.j2:90` |
| Container runtime sockets; GitHub Actions lint (tag-pinned checkout/setup-uv, no secrets) | `/var/run/docker.sock`/podman socket; CI on push/PR | `ansible/tasks/container_runtime.yml:10-20`; `.github/workflows/lint.yml` |
| OpenShift API/insight via VIPs (guest-side) | keepalived VIPs `.5`/`.6` or host HAProxy (above); kubeadmin/kubeconfig from `clusters/*/auth/` | `ansible/group_vars/all.yml:26-31`; `scripts/creds.sh` |

Host / operator entry points:

| Entry point | Reference |
|-------------|-----------|
| `make` / scripts CLI (`CLUSTER`, `HTTP_PORT`, `HTTP_BIND`, `BMC_ACTION`, `NODE`, `ISO_BASE_URL`, extra-vars `-e ...`) | `Makefile`; `scripts/lib.sh:22-26` (`require_cluster_name` regex) |
| Ansible extra-vars and `group_vars/all.yml` topology (names, counts, modes, bond layout) | `ansible/group_vars/all.yml`; validated by `ansible/tasks/validate.yml` |
| Environment: `HOME` (ssh pubkey path `~/.ssh/id_ed25519.pub`), `TMPDIR`→`.scratch`, `XDG_RUNTIME_DIR` (podman socket probe), libvirt URI env in scripts | `ansible/lifecycle/generate-configs.yml:16`; `scripts/lib.sh:15-20`; `ansible/tasks/container_runtime.yml:10-16` |
| Local files treated as trusted input: `pull-secret.json`, `~/.ssh/id_ed25519.pub`, generated `clusters/<c>/install-config.yaml` + `auth/`, `certs/localhost-*.pem`, `certs/mirror/*`, downloaded tarballs in `build/` | `ansible/lifecycle/generate-configs.yml:15-16`; `scripts/bootstrap.sh:111-114`; `scripts/build/build-pxe.sh:69-87` |
| libvirt via `qemu:///system` (root or libvirt-group; `sudo virsh` fallback) + container sockets (`/var/run/docker.sock`, podman socket) | `ansible/group_vars/all.yml:5`; `scripts/lib.sh:62-80`; `ansible/tasks/container_runtime.yml` |
| qemu hook installed to `/etc/libvirt/hooks/qemu` (cgroup `memory.high` writer; guest name from libvirt args, XML on stdin) | `hooks/qemu`; installed via `ansible/day2/optimize.yml` (see `docs/memory-optimization.md`) |
| systemd --user unit for sushy; NetworkManager dnsmasq drop-ins `/etc/NetworkManager/dnsmasq.d/ocp-<cluster>.conf` (root) | `ansible/templates/sushy/sushy-emulator.service.j2`; `ansible/lifecycle/host-dns.yml:20-22` |
| CI: GitHub Actions lint workflow (checkout + `make lint`) | `.github/workflows/lint.yml` |

### Entry points listed nowhere before (this model is their first record)

All of the above were undocumented as a surface. No prior threat model or
`SECURITY.md` existed in the repo (search: no `THREAT*`/`SECURITY.md` files,
no "threat model" text). Conversely, no modeled entry point was found that no
longer exists in code; `docs/architecture.md` network/BMC descriptions still
match `ansible/group_vars/all.yml` and `ansible/templates/topology.yml.j2`.

### Inputs treated as trusted from outside a boundary

- Operator-supplied `clusters:` list flows unescaped into topology, libvirt
  XML, DNS names, paths, and manifests — bounded only by the validators in
  `ansible/tasks/validate.yml` (unique DNS-safe names, counts, modes, VIP
  offsets, subnet index) and `require_cluster_name` in `scripts/lib.sh:24`.
  Values outside those checks (e.g. arbitrary `base_domain`, disk targets,
  bond modes beyond the blocklist at `validate.yml:201-210`) reach Jinja
  templates directly.
- Third-party responses treated as authority: `openshift-install coreos
  print-stream-json` artifact URLs (`scripts/build/build-pxe.sh:78-88`,
  `scripts/build/build-ignition.sh`), release mirror at
  `mirror.openshift.com` (`scripts/bootstrap.sh:17,56,72,84,95`), `oc`
  JSON output (node/CSRs, `scripts/approve-csrs.sh`), topology JSON via `jq`
  (`scripts/install.sh`, `scripts/mirror.sh:47-53`).
- Filenames enter HTTP paths and libvirt XML from the same topology
  (`discovery_image_<cluster>.iso`, `node_<cluster>.iso`,
  `{{ node.fullname }}-{{ suffix }}.qcow2` in
  `ansible/lifecycle/setup.yml`); safe only while cluster names stay
  regex-validated.
- Runtime-fetched config: pull secret and SSH pubkey are read by Ansible
  `lookup('file', ...)` and embedded into install-config
  (`ansible/templates/install/install-config.yaml.j2:1-2`); mirror CA is
  injected as `additionalTrustBundle` when present, else a placeholder string
  is emitted (`:38-41`).

### Surface added by dependencies and deployment

- sushy-tools Redfish server (above) — the single largest listener.
- python `http.server` instances — no auth, no TLS, directory = `build/`
  (`scripts/lib.sh:118`). Anything in `build/` is fetchable by anyone who can
  reach the bind.
- Host containers: all pinned by version+digest (`janeczku/nfs-ganesha`
  digest-only — its sole tag is `latest`; `haproxy:3.2.9`, `frrouting/frr:10.4.4`,
  `registry:2.8.3`) — see risk #4/#6. Privilege/network exposure unchanged.
- libvirt modular daemons + dnsmasq per network; host NetworkManager
  dnsmasq plugin forwarding cluster domains (`ansible/lifecycle/host-dns.yml`).
- In-guest OpenShift defaults (API 6443, machine-config 22623, ingress
  80/443, MetalLB L2/BGP) — inventoried here only where the host exposes or
  fronts them (HAProxy appliance, BGP peer).

## Trust boundaries and data flow

The model assumes one boundary the code actually enforces well (host user vs.
world) and several it names but does not enforce. Read "boundary" below as
"where the design claims a transition", with enforcement noted.

1. **Operator shell → host daemons (libvirt, container runtime, systemd --user).**
   The only real authentication boundary. `qemu:///system` requires root or
   libvirt-group; scripts fall back to `sudo virsh` / `become`
   (`scripts/lib.sh:62-80`). Container sockets are root-equivalent by nature
   (`ansible/tasks/container_runtime.yml`). Everything inside this boundary
   is trusted: any process running as the operator (or via `sudo`) can drive
   libvirt, sushy, and the cluster kubeconfig. No per-action authorization
   exists below this line.
2. **Host → sushy Redfish (`:8000`, `0.0.0.0`).** Crossed by `make bmc`,
   `openshift-install` (IPI), and in-cluster metal3 (Day-2). Data: power
   actions, one-time boot, VirtualMedia `Image` URL. Named validation:
   `ansible/lifecycle/bmc.yml` validates action/node/cluster enums, but
   sushy itself enforces no auth (risk #1) and clients set
   `validate_certs: false` (risk #3). Privilege transition: unauthenticated
   network caller → libvirt domain control (power/media) — undocumented
   until this model.
3. **Host HTTP server → guest firmware / sushy virtual-media fetch.**
   Loopback for Redfish path (sushy fetches on host), gateway/`0.0.0.0` for
   PXE guests (`scripts/install-upi.sh:62`). Data: ISO/kernel/initramfs/
   rootfs and, in PXE mode, role ignition files containing cluster secrets.
   No authentication or integrity check on this hop (risk #2);
   `SUSHY_EMULATOR_VMEDIA_VERIFY_SSL = False` removes the TLS option.
4. **Guest ↔ guest / cluster-internal nets.** Machine net is NAT
   (`kind: nat`, `ansible/templates/libvirt/network.xml.j2`), OOB and trunk
   are isolated/L2, storage/migration/provisioning are VLAN-tagged guests on
   trunk bonds (`ansible/group_vars/all.yml:39-52,58-80`). Isolation claim:
   VLAN tags + separate bridges. Enforcement: libvirt bridge/VLAN separation
   only; any guest with the trunk can tag traffic (VLAN hopping is a guest
   capability, bounded by the lab's trust in its own guests). Tenant-to-tenant
  boundary does not exist: all clusters share the host, each cluster's nets
   differ only by subnet index/MAC/UUID derivation
   (`ansible/templates/topology.yml.j2`).
5. **Guest → FRR BGP peer (host kernel).** MetalLB speakers peer dynamically:
   `bgp listen range <machine_cidr> peer-group ocp` with
   `no bgp ebgp-requires-policy` (`ansible/templates/frr/frr.conf.j2`).
   Any host on the machine CIDR with the node ASN can peer and inject routes
   zebra installs into the host kernel (privileged container). No MD5,
   no prefix filter. STRIDE: spoofing + tampering + elevation (risk #4).
6. **Guest → host services on the machine gateway.** Mirror registry
   (`<gw>:5000`), PXE HTTP/TFTP, host HAProxy ports, NFS `:2049`. These bind
   host-wide or gateway-wide but are intended for guests; reachability from
   the host LAN depends on bridge/NAT shape and host firewall (none managed
   by this repo). NFS export is world-writable with `no_root_squash`
   (risk #4).
7. **Build → runtime (bootstrap/downloads).** `make bootstrap` curls and
   extracts executables over HTTPS with no checksum/signature step
   (`scripts/bootstrap.sh`). Privilege transition: network bytes →
   executed-by-operator (and later `sudo`-adjacent libvirt work). This is
   the supply-chain boundary (risk #6).
8. **Secrets → code/configs.** Pull secret and SSH pubkey enter via
   `lookup('file')` (`install-config*.j2`); BMC password is a committed
   default flowing into topology, `0600` files, and in-cluster Secrets
   (risk #5). Kubeconfig/kubeadmin leave the installer in
   `clusters/<c>/auth/` and are consumed by every `oc`/`kubernetes.core`
   playbook via `KUBECONFIG`/`kubeconfig:` vars. Rotation points: none in
   code — regenerate by reinstall (`scripts/lib.sh:90-105` preserves `auth/`
   unless `FORCE_AUTH_WIPE=1`), re-run `make mirror`/`bootstrap` for certs
   (`scripts/bootstrap.sh:102-110`, `scripts/mirror.sh:59-79`).

Data flow in one line: operator edits `group_vars` → Ansible renders topology
→ libvirt defines nets/VMs → sushy (or PXE/ISO) boots guests with
installer-supplied media → installer pulls from quay/mirror → Day-2
playbooks drive `oc` with the on-disk kubeconfig. Every arrow after the
first crosses a boundary above with the validation (or lack of it) named there.

## Assets and impact

| Asset | Where it lives | Impact if stolen / corrupted / denied |
|-------|----------------|----------------------------------------|
| Host operator account + libvirt/container sockets | host user session, `qemu:///system`, docker/podman socket | Total: all VMs, all clusters, hostroot via privileged containers |
| Pull secret (`pull-secret.json`) | repo root (gitignored) | Registry/redhat.io entitlement; mirror push/pull abuse |
| Cluster kubeconfig + kubeadmin password | `clusters/<c>/auth/` (gitignored); printed by `scripts/creds.sh` | Full cluster-admin per cluster |
| BMC credential (shared `admin`/`password`) | `group_vars/all.yml:121`, rendered configs, in-cluster Secrets (`openshift-machine-api`) | Operate every node's BMC wherever auth is enforced; currently sushy ignores it, metal3 believes it |
| TLS private keys: sushy localhost, mirror CA/key | `certs/` (gitignored) | Impersonate BMC/registry; trusted by guests via `additionalTrustBundle` (mirror CA) |
| Node VM disks/images (`/var/lib/libvirt/images/*.qcow2`), BRIDGE/NFS export data | host storage pool; `build/nfs-export/<c>/` (`0777`) | Data theft/corruption; NFS `no_root_squash` widens write impact |
| Boot media + ignition (PXE mode) | `build/` served over HTTP | Secret disclosure (ignition) + boot-time code exec (media) |
| Availability of the single host | one machine runs everything | Host down = all clusters down; no HA by design (lab). `make down`/cleanup or a wedged appliance denies all clusters at once; no quotas bound node counts/sizes beyond `validate.yml` octet checks |
| Reputation/abuse egress | NAT machine net egresses to host LAN/internet (`ansible/group_vars/all.yml:39`, `kind: nat`) | Compromised guest has host's egress IP; reputation/abuse risk |

Assets the code holds that a casual reading misses: the mirror registry CA
(trusted by every node once injected), the BGP-learned route table in the
host kernel (written by a privileged container from guest speakers), and the
qemu hook's cgroup write access (`hooks/qemu` runs as root via libvirt).

## Threats per boundary (STRIDE, concrete)

History note: no fixed-vulnerability history is recorded in this repo for
these classes; `git log` shows robustness/review fixes (auth-wipe guard at
`scripts/lib.sh:90-105`, syntax/validation hardening in
`ansible/tasks/validate.yml`) rather than security incidents. Recurrence risk
is highest where a fix class already exists once — e.g. secret-file modes
were hardened file-by-file in `generate-configs.yml` (six `0600` renders);
new secret-bearing renders must follow that pattern or regress it.

| Boundary | STRIDE threats (concrete entry point) |
|----------|----------------------------------------|
| B2 sushy Redfish | **Spoofing/ Elevation:** unauthenticated `0.0.0.0:8000` caller issues power/virtual-media (all nodes, `sushy-emulator.service.j2`). **Tampering:** point `Image` at attacker ISO (`bmc.yml` InsertMedia). **DoS:** power-off loop (`force-off`/`cycle`). **Repudiation:** no audit log of Redfish calls in repo (sushy stderr only). **Info disclosure:** system inventory/UUIDs enumerable while unauthenticated. |
| B3 HTTP boot chain | **Tampering:** swap ISO/kernel/ignition in `build/` or MITM the HTTP fetch. **Info disclosure:** fetch `*.ign` / ISO over gateway bind. **Spoofing:** rogue DHCP/iPXE answer on machine net (dnsmasq is the only DHCP; a guest can race it) redirects boot. **DoS:** serve truncated/huge media. |
| B4 guest nets | **Tampering/spoofing:** guest on trunk emits tagged frames for storage/migration VLANs; guest races DHCP/DNS on machine net. **Info disclosure:** machine net NAT gives guests LAN reachability (B8). |
| B5 BGP | **Spoofing/tampering/elevation:** any machine-net host with ASN 64512 peers dynamically; announced routes land in host kernel via privileged zebra. **DoS:** withdraw/flap announcements. No auth/filter exists. |
| B6 host services | **Info disclosure/tampering:** unauthenticated registry pull/push on `:5000`; NFS `*` export read/write from any host reaching `:2049`; HAProxy fronting 6443/22623 exposes API/machine-config to anyone reaching the gateway bind. |
| B7 build→runtime | **Tampering:** compromised mirror/tarball → operator code exec (container images digest-pinned; bootstrap tarballs still unverified); unsigned `oc-mirror` failure is tolerated (warn-only, `bootstrap.sh:95-99`). |
| B8 secrets flow | **Info disclosure:** `creds.sh` stdout, `0600` gaps in future renders, topology JSON (`dump-topology.yml` is `0600` today), committed shared BMC password. **Repudiation:** shared credential = no actor attribution. |
| B1 operator boundary | **Elevation:** libvirt-group/`sudo virsh` fallback widens who can drive VMs (`scripts/lib.sh:62-80`); docker/podman socket = host-root equivalent for appliances. This is intended lab posture; recorded so it is not mistaken for a control. |

Denial-of-service exposure (no quotas anywhere in repo): unbounded guest
count/RAM from `group_vars` (host exhaustion by config, operator-only);
`maxconn 4000` is the only connection cap found
(`ansible/templates/install/haproxy.cfg.j2:10`); `python -m http.server`
and sushy have no rate/size limits in this repo; NFS/FRR/registry containers
run `restart_policy: unless-stopped` (availability of the appliance, not a
bound on abuse).

## Mitigations mapping

Existing controls, mapped to what they actually cover:

| Control | Covers | Reference |
|---------|--------|-----------|
| Loopback bind for Redfish-fetched ISO (`127.0.0.1:8099`) | B3 from non-host callers (host-fetched media only) | `scripts/install.sh:47-50`, `scripts/lib.sh:114-118` |
| `0600` on secret-bearing renders (install/agent/BMH configs, topology JSON) | B8 at-rest disclosure to other local users | `ansible/lifecycle/generate-configs.yml:51,63,97,194`; `ansible/lifecycle/dump-topology.yml:19` |
| `no_log: true` on BMC Secret apply | B8 log disclosure of that one secret | `ansible/day2/adopt.yml:115` |
| `require_cluster_name` + `validate.yml` asserts (DNS-safe unique names, modes/counts, VIP/subnet bounds) | B4/B8 config injection via cluster names; accidental topology collisions | `scripts/lib.sh:24`; `ansible/tasks/validate.yml` |
| Installer `clear_install_artifacts` preserves `auth/`; wipe only under `FORCE_AUTH_WIPE=1` | Accidental kubeconfig destruction (availability/ops, not confidentiality) | `scripts/lib.sh:90-105` |
| `.gitignore` for secrets/certs/build/auth | Accidental commit of the above | `.gitignore:2-26` |
| Examples drift redaction in docs (pullSecret/BMC password/sshKey redacted) | B8 docs disclosure | `scripts/check-examples.sh:32`; `docs/examples.md:6` |
| Selective TLS: mirror registry serves TLS with SAN-pinned cert; nodes trust it via `additionalTrustBundle` | B6 registry hop confidentiality *if* clients verify — but mirroring commands disable verify (risk #3) | `scripts/mirror.sh:59-95`; `install-config.yaml.j2:38-41` |
| Offline lint gate (ansible-lint production, shellcheck, ruff/black/mypy, render checks) in CI | Regressions in playbooks/scripts; not a runtime control | `.github/workflows/lint.yml`; `scripts/lint.sh` |
| `externallyProvisioned: true` on Day-2 BMHs | metal3 reimaging a running node via BMH enrollment | `ansible/templates/install/baremetalhosts.yaml.j2:24-28`; `ansible/day2/adopt.yml` (patch path) |
| TLS on sushy + mirror (self-signed, 365/3650 days), pinned Ansible/Python deps, FRR/provisioner image pins — gaps: clients disable verification (risk #3); installer binaries and `:latest/:lts/:2` images unpinned/unverified (risk #6) | Passive sniffing on those hops; supply-chain drift for pinned items | `scripts/bootstrap.sh:104-111`; `scripts/mirror.sh:80-86`; `ansible/requirements.yml`; `requirements*.txt` |
| SELinux `:Z` relabel on appliance binds — gap: harmless elsewhere; container capabilities remain privileged | Confinement on enforcing hosts | `ansible/appliances/*.yml` volumes |
| SSH public key only (`id_ed25519.pub`) into install-config — gap: key path is operator-chosen | Node access auth; no private-key handling in repo | `ansible/lifecycle/generate-configs.yml:16`; `ansible/templates/install/install-config.yaml.j2:2,66` |
| Cloud doc SSH(22)-only security group (advice only) — gap: nothing in-repo enforces it; in-VM `0.0.0.0` binds rely on it entirely | Cloud ingress scoping | `docs/cloud.md:103-104` |

False-claim catch (highest value, per review charter): **no doc in this repo
claims mitigations the code contradicts, because no security doc existed.**
The drift found instead is in prose adjacent to security:

- `README.md:115` calls `openshift-install` "pinned"; `scripts/bootstrap.sh`
  downloads the version from `OCP_CHANNEL`/`OCP_VERSION` (default: newest in
  channel) with no checksum — "pinned" overstates the control. Recorded as
  risk #6; README wording should not be relied on as a supply-chain control.
- `docs/variables.md:39` correctly states sushy ignores BMC creds
  ("sushy runs without auth by default", `group_vars/all.yml:117-119`) — but
  any reader inferring "BMC is authenticated" from the presence of
  `bmc_username`/`bmc_password` in configs would be wrong. This model is the
  correction of record.
- `docs/fidelity.md` ("Secure Boot available in firmware but not enabled
  on the domains") and `docs/cloud.md` (SSH-only ingress) were checked
  and are accurate as stated (domain template sets no `secureboot`). These
  were the only security-adjacent claims found that verify; the items
  above are the false/overstated ones.
- `docs/disconnected.md:116-124` "cut the cord" is manual and optional;
  default `kind: nat` still allows guest egress (risk #8). "Disconnected"
  describes image sourcing, not a network air gap, until the operator flips
  the kind.

Threats with no mitigation (ranked): risks #1, #2, #4 (BGP/NFS/registry
auth), #3, #6, #7, #10, #11 above. Single point of failure: the **operator shell +
libvirt socket** carries every high-impact threat in the model — there is no
second control behind it, by lab design. Second SPOF: sushy's unauthenticated
listener is the one control (bind) carrying B2 entirely; host firewall is
outside this repo.

## Abuse cases (documented scenarios, not demonstrated)

- **Hostile-but-authenticated cluster user** (holds a kubeconfig): can patch
  BMHs/BGP/MetalLB objects the API allows, create LoadBalancer services that
  consume the BGP/L2 pools, and reach the machine-gateway services (B6) —
  registry, PXE HTTP, NFS — without any repo code distinguishing them. Enabling
  path: `clusters/<c>/auth/kubeconfig` is cluster-admin; no repo-side RBAC
  scoping exists.
- **Guest-configured exhaustion:** a cluster definition with large
  `memory_mib`/node counts (`group_vars/all.yml`) provisions until the host
  fills; no quota check in `validate.yml` beyond shape. Enabling path:
  `ansible/lifecycle/setup.yml` creates volumes/domains idempotently with no
  host-capacity gate (`scripts/check-prereqs.sh` warns only).
- **Workflow gaming via CSR window:** during UPI install, any Pending CSR is
  approved sight-unseen (`scripts/approve-csrs.sh:39-45`); a rogue guest
  presenting a CSR in that window joins as a node. Window is install-scoped
  (background loop in `scripts/install-upi.sh:81-85`), which bounds but does
  not remove it.
- **Trust in client-side enforcement:** `validate_certs: false`,
  `disableCertificateVerification`, `--insecure` mirroring, and
  `VMEDIA_VERIFY_SSL = False` all trust the network peer because the client
  was told not to check (risks #2/#3). Any future "verified" claim must fix
  the client side here, not just add server certs.
- **Quote-unquote "air-gapped" egress:** with default NAT, a guest (or
  compromised pod) can egress to the LAN/internet despite disconnected image
  sourcing; the manual `isolated` flip in `docs/disconnected.md` is the only
  control and is easy to omit in a rebuild.

- **Quota bypass / cluster-wide destruction:** an operator (or kubeconfig
  holder) sets huge `memory_mib`/`vcpus`/disks in `all.yml` (no host-RAM
  gate in `validate.yml`/`setup.yml`); `make down` / `cleanup.yml`
  destroys every domain in the derived topology in one command.
  Enabling path: `ansible/lifecycle/setup.yml`/`cleanup.yml` ->
  `domain.xml.j2`.
- **Data scraping via libvirt group:** any local user in the libvirt
  group can `virsh dumpxml`/attach to any guest console; `creds.sh`
  prints kubeadmin password to stdout for anyone who can run it.
  Enabling path: `scripts/lib.sh:75-91`; `scripts/creds.sh:29`.
- **Trust in client-side enforcement / arbitrary Redfish media:** BMC
  actions trust caller-supplied `iso_base_url`/bootdev and sushy does
  not verify fetched images (`VMEDIA_VERIFY_SSL = False`); any
  in-cluster caller reaching Redfish can boot arbitrary media.

## Response readiness (note only)

- **Audit trail:** no repo-managed audit logging for sushy Redfish calls,
  HTTP artifact fetches (`python -m http.server` stderr to
  `.scratch/iso-http.log`, `scripts/lib.sh:118-119`), BGP route changes, or
  CSR approvals (stdout `log` lines in `approve-csrs.sh` only). HAProxy logs
  to stdout (`haproxy.cfg.j2:12`). An investigator has host journals for
  systemd/docker if the operator preserved them; the repo itself keeps none.
- **Disclosure path:** `SECURITY.md` (repo root) is the disclosure
  entry point. No dedicated security contact, embargo process, or
  response/fix timeline is documented there or here; do not invent
  one. Supported versions: none declared; tags `v1.0.0`-`v1.3.0` exist
  but no support window is documented anywhere in code or docs.
  `v1.0.0`–`v1.3.0` exist but no support window is documented anywhere in
- **Report→fix path:** undocumented. The only process artifacts are
  `git log` subjects and the lint gate; there is no documented triage,
  embargo, or release path for a security fix. Recorded as a gap, not
  designed here.

## Maintenance

Update this file in the same change that adds/removes a listener
(`Makefile`, `scripts/lib.sh`, `scripts/mirror.sh`, `ansible/appliances/*`,
`ansible/templates/sushy/*`, `ansible/templates/libvirt/*`), a trust
boundary (new host service, new guest-reachable port), or a secret flow (new
rendered file, new credential). Re-verification commands: search for bind
addresses (`0.0.0.0`, `127.0.0.1`, `network_mode: host`, `privileged`),
`validate_certs`, `no_log`, and `mode: "06` renders; confirm each row above
still resolves. Owner and cadence: none named in repo — this model does not
invent either.
