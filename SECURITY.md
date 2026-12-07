# Security policy

vmetal-openshift is a single-host lab that emulates baremetal OpenShift with
KVM guests. It is not a hardened production service. Read
[docs/THREAT_MODEL.md](docs/THREAT_MODEL.md) before exposing any part of it
beyond the host: the Redfish BMC listener, the HTTP boot chain, and the
privileged host appliances have the gaps listed there. Do not rely on
`bmc_username`/`bmc_password` for BMC authentication — sushy runs without
auth by default (`ansible/group_vars/all.yml`).

## Supported versions

No support window is declared. Git tags exist (`v1.0.0` and later) but no
tag is documented as security-supported; treat `main` as the only
maintained line until a maintainer publishes otherwise.

## Reporting a vulnerability

No disclosure address, form, or embargo process is documented in this
repository. To avoid inventing one here: open a private vulnerability report
through the GitHub repository's Security > Advisories ("Report a
vulnerability") if the hosting repo has it enabled, or contact the repo
owner through GitHub. Include the affected file/path, the boundary crossed
(see THREAT_MODEL.md), and a minimal reproduction against a local lab only —
do not test against systems you do not own.

There is no documented timeline for acknowledgement or fix. That gap is
recorded in docs/THREAT_MODEL.md ("Response readiness"), not papered over
here.
