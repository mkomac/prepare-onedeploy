# prepare-onedeploy

[![GitHub](https://img.shields.io/badge/GitHub-mkomac%2Fprepare--onedeploy-blue?logo=github)](https://github.com/mkomac/prepare-onedeploy)
[![Platform](https://img.shields.io/badge/platform-Ubuntu%2024.04-orange?logo=ubuntu)](https://ubuntu.com)
[![OpenNebula](https://img.shields.io/badge/OpenNebula-7.2-white?logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAxMDAgMTAwIj48Y2lyY2xlIGN4PSI1MCIgY3k9IjUwIiByPSI1MCIgZmlsbD0iI2ZmNjYwMCIvPjwvc3ZnPg==)](https://opennebula.io)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

A single idempotent bash script that fully prepares a bare **Ubuntu 24.04 LTS** server for an [OpenNebula](https://opennebula.io) all-in-one deployment using the official [one-deploy](https://github.com/OpenNebula/one-deploy) Ansible-based installer.

**All-in-one** means the OpenNebula Frontend and KVM hypervisor node run on the same physical or virtual machine — the simplest topology for labs, proofs of concept, and demos.

> Initially developed by **Mladen Komac**, Cloud Solution Architect for AI Factories at OpenNebula, for the **OneNext26** conference demo. Generalized for broader community use as `prepare-onedeploy`.

---

## What it does

The script runs 8 steps in sequence, printing colored output at each stage so you can follow along live:

| Step | What happens |
|------|-------------|
| **0** | Updates all system packages. If a kernel update requires a reboot, exits cleanly and tells you to reboot first. |
| **1** | Configures the OpenNebula APT repository — **Enterprise Edition** (if a token is provided) or **Community Edition** (default). GPG key is installed and credentials are stored securely. |
| **2** | Installs all one-deploy build dependencies and a full set of network and system troubleshooting tools. |
| **3** | Generates an `ed25519` SSH key pair for root and authorizes it on `127.0.0.1`. Ansible connects via SSH even to localhost, so this is required. |
| **4** | Auto-detects the physical NIC, reads its hardware MAC from sysfs, and writes a `netplan` bridge config (`br0`). The host IP moves from the NIC to the bridge. |
| **5** | Applies the netplan config with `netplan apply`, verifies `br0` has the correct IPv4 address, and tests gateway reachability. |
| **6** | Installs `hatch` via `pipx`, pins `virtualenv<20.27.0` (known compatibility fix), clones the `one-deploy` repository, and installs all required Ansible collections via `make requirements`. |
| **7** | Generates a ready-to-use Ansible inventory file at `/root/one-deploy/inventory/one-deploy.yml`. |

The script is **idempotent** — each step checks whether the work is already done before repeating it. Safe to re-run after any failure.

---

## Requirements

- **OS:** Ubuntu 24.04 LTS (bare metal or VM)
- **Access:** Must be run as `root`
- **Network:** Internet access required (apt packages, GitHub clone, Ansible Galaxy)
- **VMware VM:** If this host is a VMware VM, the vSwitch portgroup must have **Promiscuous Mode**, **MAC Address Changes**, and **Forged Transmits** set to **Accept** — otherwise VM-to-gateway traffic will be silently dropped by the vSwitch

---

## Configuration

Open `prepare-onedeploy.sh` and edit the configuration block at the top before running:

```bash
# ── Network ────────────────────────────────────────────────────────────────
HOST_IP="192.168.1.10"       # IP of this host (moves to br0 after bridging)
HOST_PREFIX="24"             # subnet prefix length
GATEWAY="192.168.1.1"        # physical network gateway
DNS_SERVER="192.168.1.5"     # DNS server for host and VMs
DNS_SEARCH="opennebula.local"

# ── VM IP pool ─────────────────────────────────────────────────────────────
VM_IP_START="192.168.1.11"   # first IP OpenNebula will assign to VMs
VM_IP_SIZE="9"               # number of IPs in the pool (.11 through .19)

# ── OpenNebula ─────────────────────────────────────────────────────────────
ONE_VERSION="7.2"
ONE_PASS="OpenNebula#123"    # oneadmin web UI password — change this!

# ── Enterprise Edition (optional) ──────────────────────────────────────────
ONE_EE_TOKEN=""              # set to "USER:PASSWORD" for Enterprise Edition
                             # leave empty to use Community Edition
```

---

## Enterprise Edition

If you have an OpenNebula support subscription, set your token:

```bash
ONE_EE_TOKEN="IyLBhWwg:QU8uJeZt"   # replace with your actual token
```

The token format is `USER:PASSWORD` — both parts are random strings provided by OpenNebula Systems with your subscription.

When `ONE_EE_TOKEN` is set the script will:

- Configure the APT repository to point to `enterprise.opennebula.io`
- Store credentials securely in `/etc/apt/auth.conf.d/opennebula.conf` (token never appears in `sources.list`, which could be world-readable)
- Inject `one_token` into the generated Ansible inventory so `one-deploy` also authenticates to the Enterprise repository during deployment

When `ONE_EE_TOKEN` is empty (default), the Community Edition repository at `downloads.opennebula.io` is used automatically — no token needed.

> See the [official repository documentation](https://docs.opennebula.io/7.2/software/installation_process/manual_installation/opennebula_repository_configuration/) for details.

---

## Usage

### 1. Clone the repository

```bash
git clone https://github.com/mkomac/prepare-onedeploy.git
cd prepare-onedeploy
```

### 2. Edit the configuration

```bash
vim prepare-onedeploy.sh
# adjust HOST_IP, GATEWAY, DNS_SERVER, ONE_PASS, ONE_EE_TOKEN etc.
```

### 3. Run the script

```bash
chmod +x prepare-onedeploy.sh
bash prepare-onedeploy.sh
```

### 4. Deploy OpenNebula

When the script completes successfully, it prints the exact commands to run:

```bash
cd /root/one-deploy
source ~/.bashrc          # ensure /root/.local/bin (hatch) is on PATH
hatch shell               # activate the Ansible/one-deploy environment

# verify Ansible can reach the host
ansible -i inventory/one-deploy.yml all -m ping -b

# run the deployment
make I=inventory/one-deploy.yml
```

---

## Troubleshooting tools installed

The following tools are installed in Step 2 to make post-deployment diagnosis easier:

| Tool | Package | Purpose |
|------|---------|---------|
| `ifconfig`, `netstat`, `route` | `net-tools` | Classic network inspection |
| `arping` | `iputils-arping` | ARP-level reachability — critical for diagnosing bridge/VMware vSwitch issues |
| `ping` | `iputils-ping` | Basic connectivity test |
| `traceroute` | `traceroute` | Hop-by-hop routing inspection |
| `tcpdump` | `tcpdump` | Packet capture on `br0` or VM tap interfaces |
| `nmap` | `nmap` | Port and host scanning |
| `curl`, `wget` | `curl`, `wget` | HTTP/API testing (OpenNebula has a REST API) |
| `dig`, `nslookup` | `dnsutils` | DNS troubleshooting |
| `brctl` | `bridge-utils` | Inspect bridge members and STP state |
| `ip`, `ss` | `iproute2` | Modern network stack inspection |
| `iperf3` | `iperf3` | Bandwidth testing between host and VMs |
| `htop` | `htop` | Interactive CPU/memory/process monitor |
| `iotop` | `iotop` | Per-process disk I/O monitor |
| `sar`, `iostat` | `sysstat` | Historical resource statistics |
| `lsof` | `lsof` | List open files and network ports |
| `strace` | `strace` | Syscall tracing for deep debugging |
| `jq` | `jq` | JSON parsing for OpenNebula API responses |
| `vim` | `vim` | Editor for quick config changes |

---

## Known issues and fixes

### `propose_interpreters` error from hatch

```
Environment `default` is incompatible:
module 'virtualenv.discovery.builtin' has no attribute 'propose_interpreters'
```

**Cause:** `hatch 1.16.2` is incompatible with `virtualenv >= 20.27.0` which removed the `propose_interpreters` attribute.

**Fix (automatically applied by the script):**
```bash
hatch env remove default
pipx inject hatch "virtualenv<20.27.0"
```

### `hatch: command not found` after the script completes

`hatch` is installed to `/root/.local/bin` which is not on PATH by default in a non-login shell.

**Fix:**
```bash
source ~/.bashrc
```

The script permanently adds `/root/.local/bin` to `/root/.bashrc` — this only affects the current shell session before sourcing.

### VMs can ping the host but cannot reach the gateway (VMware only)

**Cause:** The vSwitch portgroup is dropping frames with the VM's MAC address because **Forged Transmits** is disabled. The VM generates traffic with a MAC that was not assigned to the physical port.

**Fix:** In vSphere Client → Networking → your portgroup → Edit settings → Security, set all three to **Accept**:

| Setting | Value |
|---------|-------|
| Promiscuous Mode | Accept |
| MAC Address Changes | Accept |
| Forged Transmits | Accept |

### `make: command not found` inside the script

Happens when `make` was not correctly detected by `dpkg -l` (e.g. listed as known but not installed with status `ii`).

**Fix:**
```bash
apt-get install -y make
```

Then re-run the script — it will skip completed steps.

---

## Repository structure

```
prepare-onedeploy/
├── prepare-onedeploy.sh   # the main script
├── README.md              # this file
└── LICENSE                # MIT
```

---

## Related

- [prepare-onedeploy](https://github.com/mkomac/prepare-onedeploy) — this repository
- [one-deploy](https://github.com/OpenNebula/one-deploy) — official OpenNebula Ansible-based installer
- [OpenNebula documentation](https://docs.opennebula.io/7.2)
- [OpenNebula repository configuration](https://docs.opennebula.io/7.0/software/installation_process/manual_installation/opennebula_repository_configuration/)

---

## License

MIT — see [LICENSE](LICENSE).

Copyright (c) 2026 Mladen Komac
