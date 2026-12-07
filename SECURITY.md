# Security policy

## Scope

vmetal-openshift is a single-host lab that emulates baremetal OpenShift with
KVM guests. It is not a hardened production service. Read
[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) before exposing any part of it
beyond the host: the Redfish BMC listener, the HTTP boot chain, and the
privileged host appliances have the gaps listed there. Do not rely on
`bmc_username`/`bmc_password` for BMC authentication — sushy runs without
auth by default (`ansible/group_vars/all.yml`, threat-model risk #1).
In particular:

- The emulated BMC (sushy Redfish, port 8000) and the ISO/PXE HTTP
  server (port 8099) run without authentication by default (risk #1).
- The default BMC password (`admin`/`password` in
  `ansible/group_vars/all.yml`) is committed to the repository and is
  a placeholder; change it before any shared use, and do not reuse a
  real BMC password with this default left in place elsewhere (risk #5).
- TLS verification is disabled on the lab's own Redfish and
  image-mirror client paths. Do not route those paths over untrusted
  networks (risk #3).
- Bootstrap downloads (`scripts/bootstrap.sh`) are fetched over HTTPS
  without checksum or signature verification (risk #6).

Clusters created by this lab are upstream OpenShift installations;
vulnerabilities in OpenShift, RHCOS, sushy-tools, or the container
images used by the host appliances belong to those projects. Report
them there. Issues in this repository's playbooks, scripts, templates,
or host appliances are in scope here.

## Supported versions

Only the current `main` branch is supported; security fixes land on
`main` first and are not backported. No support window is declared.
Git tags exist (`v1.0.0` and later; `v1.3.0` and earlier exist) but no
tag is documented as security-supported — treat any tagged release as
a snapshot, not a supported line, and treat `main` as the only
maintained line until a maintainer publishes otherwise.

## Reporting a vulnerability

No dedicated security contact, disclosure address, form, or embargo
process is documented in this repository. To avoid inventing one here:
open a private vulnerability report through the GitHub repository's
Security > Advisories ("Report a vulnerability") if the hosting repo
has it enabled, or contact the repo owner through GitHub. For issues
that would be unsafe to describe publicly in detail, use that private
path if available; otherwise open an issue on the repository's GitHub
issue tracker with the minimum detail needed to start the conversation
(e.g. that more detail is available privately) rather than exploit
specifics. Include in either case the affected file/path, the boundary
crossed (see THREAT_MODEL.md), and a minimal reproduction against a
local lab only — do not test against systems you do not own.

There is no documented timeline for acknowledgement or fix, and no
response-time or fix-time commitment exists. That gap is recorded in
docs/THREAT_MODEL.md ("Response readiness"), not papered over here.
Fixes, when made, land as normal commits on `main` and are covered by
`make lint`.

## What not to expect

- No bounty, no coordinated-disclosure timeline, and no private
  security mailing list.
- The lab is not hardened for multi-tenant or hostile-guest use; see
  the risk-ranked summary in the threat model. Reports that restate
  those documented postures without a new code path are unlikely to
  change the design, though they may improve the documentation.
