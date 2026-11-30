# Homelab

A self-hosted infrastructure lab built on a donated office PC, running Proxmox VE with
containerised network services, monitoring, intrusion detection, workflow automation and
an isolated environment for publishing client demo sites.

Built and documented by **Piergabriel Grande** — ICT at an ISP in Bonaire, Caribbean Netherlands.

> Network addresses in this document are illustrative. Hostnames, public endpoints,
> credentials and tokens are deliberately absent.

---

## Why

I manage networks and monitoring at work (LibreNMS, ticketing, customer support). This lab
is where I test things before they touch production, and where I learn the parts of the
stack I don't touch day to day: virtualisation, reverse proxying, IDS, tunnelling and automation.

Everything here was built from scratch, including the mistakes. The
[Problems solved](#problems-solved) section is the part I'd actually point an interviewer at.

---

## Architecture

```mermaid
graph TD
    ISP[Fiber ONT<br/>bridge mode] --> R[GL.iNet Flint 2<br/>Firewall · SQM · DHCP · VLANs<br/>WireGuard server]
    R --> PC[Workstation<br/>2.5GbE direct]
    R --> NVR[NVR + 6 PoE cameras]
    R --> PVE[Proxmox VE 9.x]

    PVE --> CT110[CT110 · AdGuard Home<br/>DNS + filtering]
    PVE --> CT111[CT111 · Nginx Proxy Manager<br/>+ CrowdSec]
    PVE --> CT112[CT112 · Uptime Kuma]
    PVE --> CT113[CT113 · n8n]
    PVE --> CT114[CT114 · Demo environment<br/>network-isolated]
    PVE --> CT115[CT115 · Homepage]
    PVE --> CT116[CT116 · Private web app<br/>internal CA · proxy-only]

    CT111 -.reverse proxy.-> CT110
    CT111 -.reverse proxy.-> CT112
    CT111 -.reverse proxy.-> CT113
    CT111 -.reverse proxy.-> CT115
    CT111 -.HTTPS · allowlist.-> CT116
    CT112 -.alerts.-> D[Discord]
    CT111 -.alerts.-> CT113
    CT113 -.alerts.-> D
    CT114 -.outbound tunnel.-> CF[Cloudflare]
```

---

## Hardware

| Component | Spec | Role |
|---|---|---|
| Host | HP desktop, Intel i5-8400 (6C/6T), 16 GB DDR4, 310 W PSU | Proxmox hypervisor |
| Boot disk | 256 GB NVMe (M.2 2280, PCIe Gen3) | Proxmox + container rootfs, ext4 |
| Data disk | 256 GB SATA SSD | LVM-Thin pool |
| Router | GL.iNet Flint 2 (OpenWrt) | Routing, firewall, SQM, VLANs, DHCP, WireGuard |
| Switch | Cisco Catalyst 2960G | Managed L2 — configured, currently offline (see [Decisions](#design-decisions)) |
| WAN | Fiber 500/20, ONT in bridge mode | Internet |
| CCTV | NVR with 6 PoE cameras | Recording, PoE handled by the NVR itself |
| UPS | Line-interactive, pure sine wave, 1440 VA | Ride-through for outages; NUT-driven shutdown planned |

Idle draw for the whole stack is roughly 35–45 W.

---

## Network

- **Topology:** flat `/24` for infrastructure, static addresses for services, DHCP pool above `.100`
- **VLANs on the router:** Main, Guest, IoT — the IoT segment is being extended to cover
  CCTV and smart-home devices, which are the least trustworthy things on any home network
- **DNS:** AdGuard Home as primary, a public resolver as secondary so the house keeps
  resolving if the hypervisor is powered down
- **Internal names:** resolved locally, proxied by Nginx Proxy Manager to the right container
- **WAN:** the ISP device runs in bridge mode; the Flint is the only router and the only
  firewall. **Nothing is port-forwarded.** Verified with an external scan: all 1056 common
  ports stealthed, no UPnP response.
- **Remote access:** WireGuard terminated on the router, reached through dynamic DNS.
  No management interface is exposed to the internet.

### WAN migration

The lab was built on satellite internet in bridge mode and later moved to fiber. Because
the router owned all addressing, DHCP, DNS and firewalling from the start, the migration
was a cable swap plus PPPoE credentials — no internal reconfiguration. Latency to Miami
dropped from ~80 ms to ~42 ms.

### Traffic shaping

SQM with `cake`, shaper set below measured throughput so the queue lives on the router
rather than in the ISP's buffer.

| | Before | After |
|---|---|---|
| Bufferbloat grade | F | **A** |
| Added latency under load | +200 ms class | **single-digit ms** |

---

## Services

| CT | Service | Purpose |
|---|---|---|
| 110 | AdGuard Home | Network-wide DNS, ad/tracker filtering, local name resolution |
| 111 | Nginx Proxy Manager + CrowdSec | Reverse proxy, TLS termination, log-based IPS |
| 112 | Uptime Kuma | Service monitoring, Discord alerting |
| 113 | n8n | Workflow automation, alert pipelines |
| 114 | Demo environment | Isolated hosting for client demo sites |
| 115 | Homepage | Single dashboard for every service |
| 116 | Private web app | Personal single-user app, LAN and VPN only |

All run as LXC containers with static addresses. Containers that need Docker run privileged
with `nesting=1,keyctl=1` (see [Problems solved](#problems-solved)).

---

## Demo environment

A separate container for showing work-in-progress sites to clients and reviewers without
exposing anything else. This is the only machine in the lab that accepts inbound traffic
from the internet, so it is treated as untrusted.

**How it publishes.** Each site is a git clone of its own private repository. Sites bind to
no host port at all — they exist only on a private Docker network. A `cloudflared` sidecar
opens an **outbound** connection to Cloudflare, which then forwards visitors in. The result
is a public HTTPS URL with **zero inbound ports opened** on the network.

**How the repos stay clean.** Production configuration lives in the repository's own
`docker-compose.yml`. The lab never edits that file; it adds a `docker-compose.override.yml`
that Compose merges automatically, swapping the production tunnel for an ephemeral one.
`git pull` therefore never conflicts, and the repository stays deployment-ready for its
real target.

**How access is controlled.** Each site runs with an application-level demo password, and
in a non-production mode that emits `noindex` and a blocking `robots.txt` so demo URLs
never reach search engines. Repositories are pulled with per-repository **read-only deploy
keys**, not account credentials — the server can fetch code and nothing else.

**How it is isolated.** Host firewall rules let the container reach the internet but
**reject all traffic toward the LAN**, so a compromised demo cannot reach the hypervisor or
any other service. Its resolver is set to a public one rather than the internal DNS, so
that isolation does not break name resolution.

### Control panel

A small control panel written against the Python standard library only — no framework, no
dependencies — serving a dashboard that lists every project, its state, and its current
public URL.

It starts, stops, updates and removes projects, provisions a new one end to end (generates
the deploy key, clones, writes the scaffolding), and edits each project's environment file
in the browser. Long operations run on background threads and **stream their output live**
to the page, so an image build shows progress instead of an unresponsive button.

The panel is reachable only from the admin workstation and the VPN subnet, enforced by host
firewall rules rather than by application logic. Its resource usage surfaces in Homepage
through a Glances API endpoint.

### Verification script

Security posture is checked by a script rather than by memory. It asserts that the container
cannot reach the LAN, that it can still reach the internet, that no container publishes a
host port, that every environment file is mode `600` and carries a demo password, that no
site is running in production mode, and it prints the live URL of anything currently
exposed. Running it with everything stopped and again with everything running makes the
attack surface explicit.

```
== Network isolation ==
  OK     cannot reach the hypervisor
  OK     cannot reach the rest of the LAN
  OK     outbound internet works
  OK     panel accepts the admin workstation only

== Docker published ports ==
  OK     no container publishes a port

== Projects ==
  --- site-a [stopped]
  OK       env file mode 600
  OK       demo password set
  OK       demo mode (not indexable)
```

---

## Private web app

A personal, single-user web app (Node + SQLite in Docker) used daily from a phone
as an installable PWA. It is never published to the internet; the design goal was
that every layer would still hold if the one in front of it failed.

| Layer | Control |
|---|---|
| Internet | No port forwarding. Reachable only on the LAN or through WireGuard |
| Reverse proxy | `allow` for the LAN and VPN subnets, `deny all` for everything else |
| Transport | HTTPS with a certificate from an **internal CA** whose root is installed on the phone. Android requires a secure context to install a PWA and run its service worker |
| App port | Reachable **only from the reverse proxy**, enforced in the `DOCKER-USER` chain (see below why not `INPUT`) |
| Application | Own login, signed session cookie, lockout after repeated failures keyed on the client IP |
| Process | Runs as an unprivileged user in the container |
| Data | Nightly hot backup of the database plus the Proxmox backup job |

Code is pulled with a read-only deploy key and never edited on the server. Updates
run through one script that backs up the database, pulls, **warns when the new
release expects an environment variable the local config does not have**, rebuilds,
and waits for the health check ([`scripts/apps/update-app.sh`](scripts/apps/update-app.sh)).

A posture script running on the hypervisor checks every layer it can reach
automatically: reachability from each other container, firewall rules, certificate
validity against the internal CA, secret permissions, backup coverage, and whether
the app can be fooled by a forged client IP
([`scripts/security/check-private-app.sh`](scripts/security/check-private-app.sh)).
That last check found a real issue — see
[the X-Forwarded-For entry](#a-proxy-header-that-was-configured-and-silently-ignored).

---

## Monitoring and alerting

**Uptime Kuma** checks every service plus the router and upstream connectivity, and pushes
state changes straight to Discord.

**CrowdSec** parses the Nginx access logs, bans offending IPs at the firewall and posts the
decision to Discord through an n8n webhook.

**n8n workflows** currently running:

| Workflow | Trigger | What it does |
|---|---|---|
| CrowdSec relay | Webhook | Formats and forwards ban decisions to Discord |
| Daily digest | Daily | Host and per-container health report |
| Disk watch | Every 6 h | Proxmox API, alerts if any storage exceeds 80% |
| Backup check | Weekly | Reads vzdump task history, alerts on failures |
| Speed test | Daily | Logs throughput and latency to CSV, alerts on degradation |
| Public IP watch | Hourly | Detects WAN address changes, alerts with old and new |
| Update report | Weekly | Pending package counts for host and every container |

The daily digest joins two Proxmox API endpoints and renders host health plus a
per-container resource breakdown, appending threshold warnings only when something is
actually wrong:

```
☀️ Homelab — daily digest

Uptime: 3 days
CPU: 0.7%  ·  load 0.11
RAM: 3.2 / 15.4 GB (21%)
Root disk: 6.1 / 67.6 GB (9%)
Containers: 6 running, 0 stopped

n8n         0.7 GB   0.7% CPU
uptime      0.4 GB   0.4% CPU
nginx       0.3 GB   0.2% CPU
homepage    0.2 GB   0.5% CPU
adguard     0.1 GB   0.0% CPU

✅ All normal
```

Warnings trigger on RAM above 85%, root disk above 80%, swap in use, or any container not
running. The per-container view is what tells me whether a service is drifting.

The Proxmox API is accessed through a scoped API token rather than root credentials, and
the SSH automation uses a dedicated ed25519 key rather than a password.

---

## Design decisions

**ext4 instead of ZFS.** With 16 GB of RAM, the ZFS ARC would compete with the workloads
for memory. ext4 plus LVM-Thin gives snapshots without the memory cost.

**LXC instead of full VMs.** Every service here is Linux userland. Containers cost a few
hundred MB each instead of a gigabyte-plus, which matters at 16 GB.

**AdGuard on the hypervisor, not the router.** The router has AdGuard built in, but the
container gets more memory for cache, a full query log and snapshots. Trade-off: DNS
depends on the host being up, mitigated with a secondary upstream on the router.

**Tunnels instead of port forwarding.** Publishing demo sites through an outbound tunnel
keeps the inbound port count at zero. A forwarded port would have meant a permanently
reachable service, a certificate to manage and an attack surface that exists whether or not
anyone is looking at the demo.

**The managed switch is currently out of the path.** It was configured (static management
address, SSH, saved config) and then deliberately removed: with the router's five LAN ports
covering current needs, the switch only added a hop and ~20 W. It goes back in when port
count or VLAN trunking justifies it — the config is saved and documented.

---

## Problems solved

The useful part. Each of these cost real time to diagnose.

### Docker refusing to start inside an unprivileged LXC

```
failed to mount ... fstype: overlay ... err: permission denied
```

The overlayfs snapshotter can't mount inside an unprivileged container. Recreated the
container as privileged and enabled the required features:

```bash
pct set <id> -features nesting=1,keyctl=1
```

Weighed the trade-off: a privileged LXC is a weaker boundary, but these containers are
internal-only and the alternative (a full VM per Docker service) doesn't fit in 16 GB.

### DNS rewrites resolving everywhere except from clients

Querying the AdGuard container directly returned the right answer. Through the router it
returned NXDOMAIN. Ruled out rebind protection and client DNS override.

Root cause: OpenWrt's dnsmasq answers `.lan` queries authoritatively instead of forwarding
them upstream, so the AdGuard rewrites were never consulted. Moved the internal names into
the router's own hosts file. AdGuard still handles everything else.

### A control panel that looked broken because it was single-threaded

Pressing "start" on a project did nothing visible for minutes. The panel used a
single-threaded HTTP server and ran the image build synchronously inside the request, so
the build blocked not just that response but every other request to the panel.

Fixed by moving to a threading server, running actions on background workers, and streaming
subprocess output line by line into a per-project log the page polls. The lesson is a
general one: in a request handler, anything slower than a disk read belongs somewhere else,
and a UI that cannot report progress will be assumed broken.

### A proxy header that was configured and silently ignored

The private app rate-limits logins per client IP, so it trusts `X-Forwarded-For`
from the reverse proxy, and the proxy was configured to overwrite that header with
the real client address. A scripted test sent a request with a forged
`X-Forwarded-For` from the documentation range `203.0.113.0/24`. The app logged the
forged address.

Root cause: in nginx, `proxy_set_header` is inherited from an outer block **only if
the inner block defines none of its own**. Nginx Proxy Manager places custom
configuration at `server` level, but its generated `location /` includes its own
proxy settings — so the override was discarded and the proxy *appended* the real
address to whatever the client sent. With the framework trusting any proxy, the
leftmost, attacker-controlled entry won.

The fix belongs in the application, not the proxy: trust only the proxy's own
address, configured through the environment. The framework then ignores everything
left of the hop the proxy added, whatever the client claims. Two lessons: a security
control that is configured but never tested is an assumption, and a fix should not
depend on a proxy setting that can be lost on the next reconfiguration.

### Published Docker ports ignore INPUT rules

Restricting the app port to the reverse proxy with an `INPUT` rule looks right and
does nothing. Docker DNATs published ports in `PREROUTING`, so the traffic traverses
`FORWARD` and never touches `INPUT`. The correct place is `DOCKER-USER`, which Docker
evaluates before its own rules — and because Docker rebuilds its chains on start, the
rules are re-applied by a systemd unit ordered after `docker.service`. Verified by
attempting the connection from every other container, not by reading the ruleset.

### HTTPS by IP address fails at the handshake

A monitor pointed at `https://<proxy-ip>/api/health` failed with
`SSL alert number 112` (`unrecognized_name`). TLS clients do not send SNI for IP
literals, the proxy cannot choose a certificate, and it rejects the handshake before
looking at the Host header. Internal HTTPS services are addressed by name, full stop.

### Ephemeral tunnel URLs rotate without a restart

Two runs of the verification script minutes apart reported different public URLs for a site
that had never been restarted — ephemeral tunnels reconnect and re-issue addresses. Fine
for showing someone something now, useless for a link sent ahead of a meeting. Documented
as the deciding reason to move to named tunnels on an owned domain.

### Deploy keys cannot be shared between repositories

GitHub rejects the same deploy key on a second repository. Solved with one key per project
plus per-project `Host` aliases in the SSH client config, so each clone URL selects its own
identity:

```
Host github-<project>
  HostName github.com
  IdentityFile ~/.ssh/id_<project>
  IdentitiesOnly yes
```

### Docker bind mounts owned by the wrong user

Several images run as UID 1000 internally, but bind-mounted directories created by
Docker belong to root. It surfaces differently each time — `EACCES` from Node, and
from SQLite an `unable to open database file` (errcode 14) in a restart loop:

```bash
docker compose down && chown -R 1000:1000 ./data && docker compose up -d
```

Same root cause, three different error messages. Worth recognising on sight.

### CrowdSec failing to start after enabling notifications

```
FATAL while loading profiles for LAPI: profiles.yaml: [9:2] value is not allowed
```

YAML indentation — `notifications:` has to sit at the same level as `decisions:` and
`on_success:`. A reminder that YAML errors surface as semantic failures, not syntax ones.

### A monitoring agent that shipped without its own web assets

The distribution's Glances package omits the bundled web UI, so starting it in web mode
crashed in Starlette's static-file mount. Since only the REST API was needed, disabling the
UI was both the fix and the smaller attack surface.

### Pinned Docker tags

`uptime-kuma:latest` still points at the unmaintained v1 line. Moved to `:2` and adopted
major-version pinning across the stack — `latest` is either stale or a surprise, never what
you want.

### Serial console on modern Windows

The Cisco console cable uses a PL2303TA chip that Prolific dropped from its Windows 11
driver. Identified it from the hardware ID and the vendor's own chip-check tool, then
installed a legacy-compatible driver.

### Hardware that looked useful and wasn't

The machine shipped with a 16 GB Intel Optane module. It's an Intel RST cache device, not a
usable boot disk — too small for Proxmox and not bootable. Identified before buying
anything around it.

---

## Results

| Metric | Before | After |
|---|---|---|
| Mean DNS resolution time | 291 ms | **~3 ms** |
| DNS queries filtered | — | **~20%** |
| Bufferbloat under load | F | **A** |
| Latency to Miami | ~80 ms | **~42 ms** |
| Inbound ports open to the internet | — | **0** |
| Services monitored with alerting | 0 | 9 |
| Security controls verified by script | 0 | 2 posture scripts, run on every change |

The DNS improvement came from dropping a slow upstream, enabling optimistic caching,
raising the cache size and setting a minimum TTL — not from faster internet.

---

## Operations

- **Backups:** scheduled snapshots across all containers, with retention
- **Updates:** host and containers patched together from the hypervisor using `pct exec`
  loops, Docker services via `compose pull && up -d`, snapshots taken first so any update
  is reversible ([`scripts/maintenance/update-all.sh`](scripts/maintenance/update-all.sh)).
  A weekly n8n report posts pending counts to Discord, so updates are a decision
  rather than an unattended process
- **Hardening:** Lynis audits, `fail2ban`, unattended security upgrades, SSH key-only
  authentication, 2FA on the hypervisor
- **Verification:** scripted posture checks, periodic internal sweeps and external port scans

---

## Roadmap

- [x] WireGuard remote access
- [x] Migrate WAN from satellite to fiber
- [x] Isolated environment for publishing demo sites
- [ ] Extend the IoT VLAN to CCTV and smart-home devices, with an mDNS reflector so
      casting still works across segments
- [ ] Named tunnels on an owned domain for stable demo URLs, with identity-based access
- [ ] Internal certificate authority or DNS-01 wildcard certificates for local HTTPS
- [x] Private app behind the proxy with an internal CA, verified layer by layer
- [ ] NUT on the UPS: controlled shutdown on low battery, and automatic power-on
      when mains returns (the lab must recover unattended while I am abroad)
- [ ] Offsite backups: Proxmox Backup Server syncing to a peer's lab over a
      site-to-site WireGuard tunnel, encrypted client-side and restricted to the
      backup port only
- [ ] Ansible to make the whole build reproducible
- [ ] RAM to 32 GB, then centralised security monitoring

---

## Repository layout

```
scripts/
  maintenance/   update-all.sh · updates-check.sh
  monitoring/    speedtest-log.sh
  security/      check-demos.sh · check-private-app.sh
  firewall/      docker-user-allowlist.sh
  apps/          update-app.sh
  demos/         panel.py
systemd/         units for the panel, Glances and the firewall allowlist
n8n/             Code-node logic for each workflow
homepage/        dashboard services example
```

Scripts take their addresses from environment variables and contain no real
addresses, hostnames or credentials. Configuration files of the running services are
deliberately not in this repository: they embed secrets and internal addresses.

---

## What this covers

Virtualisation (Proxmox VE, LXC) · Networking (VLANs, DNS, DHCP, firewalling, SQM, PPPoE,
WireGuard, Cisco IOS) · Containers (Docker, Compose) · Reverse proxying and TLS · Zero-trust
tunnelling · Intrusion detection (CrowdSec) · Monitoring and alerting (Uptime Kuma, Glances)
· Automation (n8n, REST APIs, Python) · Linux administration (Debian, systemd, iptables) ·
Security hardening and verification
