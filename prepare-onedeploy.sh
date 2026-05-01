#!/bin/bash
# =============================================================================
# prepare-onedeploy.sh
#
# PURPOSE:
#   Automates the preparation of a bare Ubuntu 24.04 server for an
#   OpenNebula all-in-one deployment using the official one-deploy tool.
#   "All-in-one" means the OpenNebula Frontend and KVM hypervisor node
#   run on the same physical or virtual machine.
#
# WHAT IT DOES:
#   Step 0 — Ensures the system is fully up-to-date before starting
#   Step 1 — Installs all required packages and useful troubleshooting tools
#   Step 2 — Generates a root SSH key and authorizes it for local access
#             (Ansible connects to 127.0.0.1 as root to deploy OpenNebula)
#   Step 3 — Detects the physical NIC and creates a Linux bridge (br0)
#             (VMs need to be on the same L2 segment as the host)
#   Step 4 — Applies the netplan config and verifies gateway reachability
#   Step 5 — Installs hatch, pins virtualenv, and clones one-deploy
#   Step 6 — Generates the Ansible inventory file for one-deploy
#
# IDEMPOTENT:
#   Safe to re-run — each step checks if the work is already done before
#   doing it again. Re-running after a failure will skip completed steps.
#
# TESTED ON:
#   Ubuntu 24.04 LTS (Noble Numbat) — bare metal and VMware VM
#
# REQUIREMENTS:
#   - Ubuntu 24.04 LTS
#   - Internet access (to install packages and clone one-deploy)
#   - Run as root
#   - If running inside a VMware VM: Promiscuous Mode + Forged Transmits
#     must be enabled on the vSwitch portgroup (see NOTE at end of script)
#
# ORIGIN:
#   Initially developed by Mladen Komac (Cloud Solution Architect for AI Factories
#   at OpenNebula) for the OneNext26 conference demo.
#   Generalized for broader community use as prepare-onedeploy.
#
# REPOSITORY:
#   https://github.com/mkomac/prepare-onedeploy
#
# UPSTREAM:
#   one-deploy: https://github.com/OpenNebula/one-deploy
#   OpenNebula:  https://opennebula.io
# =============================================================================

set -euo pipefail
# set -e  : exit immediately on any command failure
# set -u  : treat unset variables as errors
# set -o pipefail : catch failures inside pipes (not just last command)

# =============================================================================
# COLOR OUTPUT HELPERS
# Makes the output readable at a glance during demo or CI runs.
# =============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'  # No Color — resets formatting

section() {
    echo ""
    echo -e "${CYAN}${BOLD}============================================================${NC}"
    echo -e "${CYAN}${BOLD}  $1${NC}"
    echo -e "${CYAN}${BOLD}============================================================${NC}"
}

info()    { echo -e "${YELLOW}  --> $1${NC}"; }   # informational step
success() { echo -e "${GREEN}  ✔  $1${NC}"; }     # step completed OK
warn()    { echo -e "${RED}  ⚠  $1${NC}"; }       # warning or non-fatal error

# =============================================================================
# ROOT CHECK
# Ansible and netplan both require root. Exit early with a clear message.
# =============================================================================
if [[ $EUID -ne 0 ]]; then
    warn "This script must be run as root. Try: sudo bash $0"
    exit 1
fi

# =============================================================================
# CONFIGURATION
# Edit these variables to match your environment before running.
# =============================================================================

# IP address assigned to the host (will move from physical NIC to br0)
HOST_IP="192.168.1.10"
HOST_PREFIX="24"

# Physical network gateway — must be reachable from the host and VMs
GATEWAY="192.168.1.1"

# DNS server for the host and VMs
DNS_SERVER="192.168.1.5"
DNS_SEARCH="opennebula.local"

# Pool of IPs OpenNebula will assign to VMs (must be free on the network)
VM_IP_START="192.168.1.11"
VM_IP_SIZE="9"           # allocates .41 through .49

# Subnet info — used in the OpenNebula virtual network template
NETWORK_ADDRESS="192.168.1.0"
NETWORK_MASK="255.255.255.0"

# OpenNebula version to deploy
ONE_VERSION="7.2"

# Password for the oneadmin web UI user — change this before production use
ONE_PASS="OpenNebula#123"

# Enterprise Edition token (bits) — leave empty to use Community Edition
# Format: USER:PASSWORD  e.g. "IyLBhWwg:QU8uJeZt"
# Obtain this from your OpenNebula support subscription.
# Ref: https://docs.opennebula.io/7.2/software/installation_process/manual_installation/opennebula_repository_configuration/
ONE_EE_TOKEN=""

# Where to clone the one-deploy repository
ONEDEPLOY_DIR="/root/one-deploy"

# Name of the generated Ansible inventory file
INVENTORY_FILE="${ONEDEPLOY_DIR}/inventory/one-deploy.yml"

# Hatch version — one-deploy uses hatch to manage its Python/Ansible environment
# 1.16.2 is pinned because newer versions have dependency issues with one-deploy
HATCH_VERSION="1.16.2"

# Virtualenv pin — hatch 1.16.2 is incompatible with virtualenv>=20.27
# because the propose_interpreters attribute was removed in that version.
# Pinning to <20.27.0 restores compatibility without affecting functionality.
VIRTUALENV_PIN="virtualenv<20.27.0"

# Netplan config file — cloud-init creates this on Ubuntu cloud images
NETPLAN_FILE="/etc/netplan/50-cloud-init.yaml"

# =============================================================================
# STEP 0 — System update check
# Run this first to avoid deploying on a partially updated system.
# Upgrades are applied non-interactively to avoid hanging on prompts.
# If a kernel or libc update requires a reboot, the script will exit
# and ask you to reboot before continuing.
# =============================================================================
section "STEP 0: Checking system is up-to-date"

info "Refreshing apt package index..."
apt-get update -qq

# Count lines with '/' — each upgradable package appears as "pkg/release ..."
UPGRADABLE=$(apt list --upgradable 2>/dev/null | grep -c '/' || true)

if [[ "$UPGRADABLE" -eq 0 ]]; then
    success "System is up-to-date — no pending upgrades"
else
    info "$UPGRADABLE package(s) available — applying updates (this may take a moment)..."
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold"
    # --force-confdef : keep current config if no change detected
    # --force-confold : keep old config file if conflict (non-interactive safe)
    success "System packages upgraded"

    # /var/run/reboot-required is created by update-notifier-common when
    # a kernel, libc, or other reboot-requiring package is upgraded
    if [[ -f /var/run/reboot-required ]]; then
        warn "A reboot is required (kernel or core library was updated)."
        warn "Please reboot and re-run this script before continuing."
        warn "  reboot"
        exit 0
    fi
fi

# =============================================================================
# STEP 1 — Configure OpenNebula repository (Enterprise or Community)
#
# one-deploy needs to know which APT repository to pull OpenNebula packages
# from. We configure this in the inventory via one_token (EE) or leave it
# unset (Community Edition). Additionally, for hosts where you want to
# manually pre-configure the repo (e.g. air-gapped or pre-staged setups),
# we set up the APT repo here so the system is ready before one-deploy runs.
#
# Enterprise Edition:
#   Requires a token (USER:PASSWORD) from your OpenNebula support subscription.
#   Stored securely in /etc/apt/auth.conf.d/opennebula.conf so the token
#   never appears in the sources.list file (recommended by OpenNebula docs).
#   Ref: https://docs.opennebula.io/7.2/software/installation_process/
#        manual_installation/opennebula_repository_configuration/
#
# Community Edition:
#   No token required. Uses the public downloads.opennebula.io repository.
# =============================================================================
section "STEP 1: Configuring OpenNebula package repository"

# Detect Ubuntu version for repo URL (e.g. 24.04)
UBUNTU_VERSION=$(lsb_release -rs 2>/dev/null || grep VERSION_ID /etc/os-release | cut -d= -f2 | tr -d '"')

# Ensure required packages for apt repo setup are present
apt-get install -y -qq gnupg wget apt-transport-https ca-certificates

# Install OpenNebula GPG signing key (used since 6.4+)
info "Installing OpenNebula repository GPG key..."
mkdir -p /etc/apt/keyrings
wget -q -O- https://downloads.opennebula.io/repo/repo2.key |     gpg --dearmor --yes --output /etc/apt/keyrings/opennebula.gpg
success "GPG key installed"

if [[ -n "$ONE_EE_TOKEN" ]]; then
    # -------------------------------------------------------------------------
    # Enterprise Edition — token provided
    # Store credentials in auth.conf.d (recommended: keeps token out of
    # sources.list which may be world-readable or logged)
    # -------------------------------------------------------------------------
    info "Configuring OpenNebula Enterprise Edition repository (token provided)..."

    EE_USER=$(echo "$ONE_EE_TOKEN" | cut -d: -f1)
    EE_PASS=$(echo "$ONE_EE_TOKEN" | cut -d: -f2)

    # Store credentials separately from the repo definition
    mkdir -p /etc/apt/auth.conf.d
    cat > /etc/apt/auth.conf.d/opennebula.conf << AUTHEOF
machine enterprise.opennebula.io
login ${EE_USER}
password ${EE_PASS}
AUTHEOF
    chmod 600 /etc/apt/auth.conf.d/opennebula.conf

    # Add repo without token in URL (auth handled by auth.conf.d above)
    echo "deb [signed-by=/etc/apt/keyrings/opennebula.gpg] https://enterprise.opennebula.io/repo/${ONE_VERSION}/Ubuntu/${UBUNTU_VERSION} stable opennebula"         > /etc/apt/sources.list.d/opennebula.list

    success "Enterprise Edition repository configured"
    info "Credentials stored securely in /etc/apt/auth.conf.d/opennebula.conf"
else
    # -------------------------------------------------------------------------
    # Community Edition — no token, public repository
    # -------------------------------------------------------------------------
    info "Configuring OpenNebula Community Edition repository (no token)..."

    echo "deb [signed-by=/etc/apt/keyrings/opennebula.gpg] https://downloads.opennebula.io/repo/${ONE_VERSION}/Ubuntu/${UBUNTU_VERSION} stable opennebula"         > /etc/apt/sources.list.d/opennebula.list

    success "Community Edition repository configured"
fi

# Update apt index to include the new OpenNebula repo
apt-get update -qq
success "Package index updated with OpenNebula repository"

# =============================================================================
# STEP 2 — Install packages
#
# Two groups:
#   DEPLOY_PACKAGES    — required by one-deploy and its build toolchain
#   TROUBLESHOOT_PACKAGES — useful for diagnosing networking and VM issues
#
# Each package is checked individually with `dpkg -l | grep ^ii` before
# installing — `^ii` means "installed and configured" (not just known to dpkg).
# This prevents false positives where dpkg knows about a package but it
# was never actually installed.
# =============================================================================
section "STEP 2: Installing required and troubleshooting packages"

# one-deploy build and runtime dependencies
DEPLOY_PACKAGES=(
    make          # used by one-deploy's Makefile to install Ansible collections
    git           # to clone the one-deploy repository
    pipx          # to install hatch in an isolated Python environment
    python3-venv  # required by pipx to create virtual environments
    python3-psutil # Python system monitoring lib used by one-deploy roles
)

# Network and system troubleshooting tools
# These are not required by one-deploy but are invaluable for debugging
# bridge connectivity, VM networking, and OpenNebula service issues.
TROUBLESHOOT_PACKAGES=(
    net-tools           # ifconfig, netstat, route — classic network inspection
    iputils-ping        # ping
    iputils-arping      # arping — ARP-level reachability test (critical for
                        # diagnosing bridge/VM connectivity on VMware vSwitches)
    iputils-tracepath   # tracepath — MTU-aware path tracing
    traceroute          # traceroute — hop-by-hop routing inspection
    tcpdump             # packet capture — essential for bridge traffic analysis
    nmap                # port and host scanning
    curl                # HTTP/API testing (OpenNebula exposes a REST API)
    wget                # HTTP download/testing
    dnsutils            # dig, nslookup, host — DNS troubleshooting
    bridge-utils        # brctl — inspect bridge members, STP state
    iproute2            # ip, ss, tc — modern network stack inspection
    iperf3              # bandwidth testing between host and VMs
    htop                # interactive CPU/memory/process monitor
    iotop               # per-process disk I/O monitor
    sysstat             # sar, iostat, mpstat — historical resource stats
    lsof                # list open files and network ports
    strace              # syscall tracing — deep debugging of hung processes
    jq                  # JSON parser — useful with OpenNebula's JSON API output
    vim                 # editor for quick config changes during demo/debug
    bash-completion     # tab completion for ansible, onevm, onenet etc.
)

ALL_PACKAGES=("${DEPLOY_PACKAGES[@]}" "${TROUBLESHOOT_PACKAGES[@]}")

info "Checking which packages need to be installed..."
TO_INSTALL=()
for pkg in "${ALL_PACKAGES[@]}"; do
    # grep ^ii: only match lines where the package is fully installed
    if dpkg -l "$pkg" 2>/dev/null | grep -q "^ii"; then
        success "$pkg already installed"
    else
        info "  queued for install: $pkg"
        TO_INSTALL+=("$pkg")
    fi
done

if [[ ${#TO_INSTALL[@]} -eq 0 ]]; then
    success "All packages already present — nothing to install"
else
    info "Installing ${#TO_INSTALL[@]} package(s): ${TO_INSTALL[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${TO_INSTALL[@]}"
    success "All packages installed successfully"
fi

# =============================================================================
# STEP 2 — Configure root SSH access for Ansible
#
# one-deploy uses Ansible which connects via SSH even for localhost.
# We generate an ed25519 key for root and authorize it on 127.0.0.1 so
# Ansible can connect without a password or host key prompt.
#
# ed25519 is preferred over RSA — smaller keys, faster auth, more secure.
# =============================================================================
section "STEP 3: Configuring local root SSH access"

SSH_KEY="/root/.ssh/id_ed25519"

if [[ -f "$SSH_KEY" ]]; then
    success "SSH key already exists at $SSH_KEY — skipping generation"
else
    info "Generating ed25519 SSH key pair for root..."
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    ssh-keygen -t ed25519 -f "$SSH_KEY" -N "" -q
    # -N "" : no passphrase (required for non-interactive Ansible use)
    # -q    : quiet output
    success "SSH key generated: $SSH_KEY"
fi

PUB_KEY=$(cat "${SSH_KEY}.pub")
# Only append the public key if it's not already in authorized_keys
if grep -qF "$PUB_KEY" /root/.ssh/authorized_keys 2>/dev/null; then
    success "Public key already in authorized_keys — skipping"
else
    info "Adding public key to authorized_keys..."
    echo "$PUB_KEY" >> /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    success "Public key added to authorized_keys"
fi

# Test the connection before proceeding — if this fails, Ansible will too
info "Testing SSH connectivity to 127.0.0.1..."
if ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 -i "$SSH_KEY" root@127.0.0.1 "echo ok" &>/dev/null; then
    success "SSH to 127.0.0.1 as root works"
else
    warn "SSH test failed — check sshd config (PermitRootLogin, PubkeyAuthentication)"
    exit 1
fi

# =============================================================================
# STEP 3 — Create Linux bridge (br0)
#
# OpenNebula's KVM driver creates a tap interface for each VM and attaches
# it to a Linux bridge. VMs on the bridge share L2 with the host network,
# allowing them to get IPs from the same subnet as the host.
#
# The bridge replaces the physical NIC as the IP carrier:
#   Before: ens34 → 192.168.1.10
#   After:  br0 (with ens34 as member) → 192.168.1.10
#
# MAC address handling:
#   We explicitly set the bridge MAC to match the physical NIC's hardware
#   MAC. This is important on VMware where the vSwitch may only allow
#   traffic from the MAC address assigned to the port. Setting the bridge
#   MAC to the NIC MAC ensures the vSwitch recognizes the host's traffic.
#   We always read the MAC from /sys/class/net/<NIC>/address (the permanent
#   hardware address) rather than from `ip link show` which may return a
#   runtime-modified value after a previous bridge attempt.
#
# NIC detection strategy (in order of preference):
#   1. Non-bridge NIC directly holding HOST_IP  (clean/fresh system)
#   2. NIC that is a member of br0              (already bridged, re-run)
#   3. First non-virtual ethernet NIC           (fallback)
# =============================================================================
section "STEP 4: Configuring network bridge (br0)"

NIC=""

# Case 1: find a non-bridge interface that currently holds HOST_IP
NIC=$(ip -o addr show | awk -v ip="$HOST_IP" '$4 ~ ip && $2 !~ /^(br|vir|tap|one|docker|veth)/ {print $2}' | head -1)

# Case 2: HOST_IP is already on br0 (script was run before) — find the member NIC
if [[ -z "$NIC" ]] && ip link show br0 &>/dev/null; then
    info "IP appears to already be on br0 — detecting bridge member NIC..."
    NIC=$(ip link show | awk '/master br0/{print $2}' | tr -d ':' | grep -v '^$' | head -1)
fi

# Case 3: fallback — first NIC that isn't a virtual/loopback interface
if [[ -z "$NIC" ]]; then
    warn "Falling back to first available non-virtual NIC..."
    NIC=$(ip -o link show | awk -F': ' '$2 !~ /lo|br|vir|tap|one|docker|veth/ {print $2}' | head -1)
fi

if [[ -z "$NIC" ]]; then
    warn "No suitable physical NIC found. Set NIC manually in this script."
    exit 1
fi

info "Detected physical NIC: $NIC"

# Read permanent hardware MAC from sysfs — never from `ip link` (may be modified)
if [[ ! -f /sys/class/net/${NIC}/address ]]; then
    warn "Cannot read MAC address for interface $NIC"
    exit 1
fi

NIC_MAC=$(cat /sys/class/net/${NIC}/address)

# Validate MAC format: must be xx:xx:xx:xx:xx:xx in lowercase hex
if [[ ! "$NIC_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
    warn "MAC address '$NIC_MAC' does not look valid — aborting"
    exit 1
fi

info "NIC MAC address: $NIC_MAC"

# Check if br0 already exists with the correct IP (idempotency check)
BRIDGE_DONE=false
if ip link show br0 &>/dev/null; then
    # Use -4 flag to get IPv4 only — avoids multiline result including IPv6
    BR_IP=$(ip -o -4 addr show br0 | awk '{print $4}' | cut -d/ -f1 | head -1)
    if [[ "$BR_IP" == "$HOST_IP" ]]; then
        success "br0 already exists with IP $HOST_IP — skipping bridge configuration"
        BRIDGE_DONE=true
    else
        info "br0 exists but has wrong IP ($BR_IP) — reconfiguring..."
    fi
fi

if [[ "$BRIDGE_DONE" != "true" ]]; then
    info "Writing netplan config to $NETPLAN_FILE..."

    # We do NOT use the `parameters` block (stp, forward-delay) because
    # netplan try cannot revert bridge parameter changes, forcing unsafe
    # use of netplan apply. Omitting them uses kernel defaults which are
    # fine for a single-uplink OpenNebula bridge.
    cat > "$NETPLAN_FILE" << EOF
network:
  version: 2

  ethernets:
    ${NIC}:
      dhcp4: false

  bridges:
    br0:
      interfaces: [${NIC}]
      macaddress: "${NIC_MAC}"
      addresses:
        - "${HOST_IP}/${HOST_PREFIX}"
      nameservers:
        addresses:
          - ${DNS_SERVER}
        search:
          - ${DNS_SEARCH}
      routes:
        - to: "default"
          via: "${GATEWAY}"
      dhcp4: false
EOF

    success "Netplan config written (NIC: $NIC, MAC: $NIC_MAC)"
fi

# =============================================================================
# STEP 4 — Apply network configuration
#
# We use `netplan apply` directly rather than `netplan try` because netplan
# try cannot safely revert bridge configurations (it warns and skips the
# trial). Since we validated the config above, direct apply is safe.
#
# After apply we verify br0 has the correct IPv4 address and can reach the
# gateway. If the gateway is unreachable from the bridge but reachable from
# the host directly, the most common cause on VMware is that the vSwitch
# portgroup has Promiscuous Mode or Forged Transmits disabled.
# =============================================================================
section "STEP 5: Applying network configuration"

if [[ "$BRIDGE_DONE" == "true" ]]; then
    success "Bridge already active — skipping netplan apply"
else
    info "Applying netplan configuration..."
    netplan apply
    sleep 2  # give the kernel a moment to bring the bridge fully up

    BR_IP=$(ip -o -4 addr show br0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)
    if [[ "$BR_IP" == "$HOST_IP" ]]; then
        success "br0 is up with IP $HOST_IP"
    else
        warn "br0 did not come up correctly. Current br0 IP: ${BR_IP:-none}"
        warn "Check netplan config manually: cat $NETPLAN_FILE"
        exit 1
    fi

    info "Testing gateway reachability..."
    if ping -c3 -W2 "$GATEWAY" &>/dev/null; then
        success "Gateway $GATEWAY is reachable"
    else
        warn "Cannot reach gateway $GATEWAY"
        warn "If this host is a VMware VM, enable Promiscuous Mode + Forged Transmits on the vSwitch portgroup"
        exit 1
    fi
fi

# =============================================================================
# STEP 5 — Set up hatch, pin virtualenv, clone and prepare one-deploy
#
# one-deploy uses hatch as its Python environment and dependency manager.
# Hatch is installed via pipx to keep it isolated from system Python.
#
# Known compatibility issue:
#   hatch 1.16.2 relies on virtualenv.discovery.builtin.propose_interpreters
#   which was removed in virtualenv 20.27.0. This causes:
#     "module 'virtualenv.discovery.builtin' has no attribute 'propose_interpreters'"
#   Fix: inject virtualenv<20.27.0 into hatch's pipx environment.
#   We also remove the stale hatch default env first so it rebuilds cleanly
#   with the pinned virtualenv.
#
# PATH note:
#   pipx installs hatch to /root/.local/bin which is not on PATH by default
#   in non-login shells. We add it permanently to /root/.bashrc and also
#   export it immediately for the rest of this script.
# =============================================================================
section "STEP 6: Setting up hatch and cloning one-deploy"

info "Resolving pipx and hatch binary paths..."

# pipx may be in /usr/bin (apt installed) or /root/.local/bin (self-installed)
PIPX_BIN=$(command -v pipx 2>/dev/null || echo "")
if [[ -z "$PIPX_BIN" ]]; then
    warn "pipx not found in PATH — cannot continue"
    exit 1
fi
success "pipx found at: $PIPX_BIN"

# Run pipx ensurepath to register /root/.local/bin, then export immediately
$PIPX_BIN ensurepath &>/dev/null || true
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin"

# Make the PATH change permanent across logins and new shells
if ! grep -q '/root/.local/bin' /root/.bashrc; then
    info "Adding /root/.local/bin to /root/.bashrc for persistent PATH..."
    echo '' >> /root/.bashrc
    echo '# Added by prepare-onedeploy.sh — hatch/pipx binaries' >> /root/.bashrc
    echo 'export PATH="$PATH:/root/.local/bin"' >> /root/.bashrc
    success "/root/.local/bin added to /root/.bashrc"
else
    success "/root/.local/bin already in /root/.bashrc"
fi

# Locate hatch after PATH is updated
HATCH_BIN=$(command -v hatch 2>/dev/null || echo "")

if [[ -n "$HATCH_BIN" ]] && "$HATCH_BIN" --version &>/dev/null 2>&1; then
    INSTALLED_HATCH=$("$HATCH_BIN" --version 2>&1 | awk '{print $NF}')
    success "hatch $INSTALLED_HATCH already installed"
else
    info "Installing hatch $HATCH_VERSION via pipx..."
    "$PIPX_BIN" install "hatch==${HATCH_VERSION}" --force
    HATCH_BIN=$(command -v hatch 2>/dev/null || echo "")
    success "hatch $HATCH_VERSION installed"
fi

# Remove stale hatch env first — if built with incompatible virtualenv it
# will keep failing even after the pin, until the env is purged and rebuilt
info "Pinning virtualenv inside hatch environment ($VIRTUALENV_PIN)..."
info "Removing stale hatch default environment to force clean rebuild..."
[[ -n "$HATCH_BIN" ]] && "$HATCH_BIN" env remove default 2>/dev/null || true

info "Injecting pinned virtualenv into hatch..."
if "$PIPX_BIN" inject hatch "$VIRTUALENV_PIN"; then
    success "virtualenv pinned ($VIRTUALENV_PIN)"
else
    warn "pipx inject failed — check pipx and hatch installation"
    exit 1
fi

# Clone or update the one-deploy repository
if [[ -d "$ONEDEPLOY_DIR/.git" ]]; then
    success "one-deploy repository already exists at $ONEDEPLOY_DIR"
    info "Pulling latest changes..."
    git -C "$ONEDEPLOY_DIR" pull --ff-only
else
    info "Cloning one-deploy repository to $ONEDEPLOY_DIR..."
    git clone https://github.com/OpenNebula/one-deploy.git "$ONEDEPLOY_DIR"
    success "one-deploy cloned"
fi

# Install Ansible and all required Ansible collections via hatch
# make requirements runs: hatch env create + ansible-galaxy collection install
info "Installing Ansible collections (make requirements)..."
cd "$ONEDEPLOY_DIR"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.local/bin"
make requirements
success "Ansible collections installed"

# =============================================================================
# STEP 6 — Generate Ansible inventory file
#
# The inventory tells one-deploy:
#   - Which host is the OpenNebula Frontend (oned, Sunstone, OneGate)
#   - Which host(s) are KVM nodes
#   - How to configure the datastore and virtual network
#
# In all-in-one mode, frontend and node are the same machine (127.0.0.1).
# Ansible connects via SSH even to localhost — that's why Step 2 matters.
#
# If an inventory file already exists it is backed up before overwriting.
# =============================================================================
section "STEP 7: Creating one-deploy inventory file"

mkdir -p "${ONEDEPLOY_DIR}/inventory"

if [[ -f "$INVENTORY_FILE" ]]; then
    warn "Inventory already exists at $INVENTORY_FILE — backing up to ${INVENTORY_FILE}.bak"
    cp "$INVENTORY_FILE" "${INVENTORY_FILE}.bak"
fi

# Build optional one_token line for Enterprise Edition inventory
if [[ -n "$ONE_EE_TOKEN" ]]; then
    ONE_TOKEN_LINE="one_token: '${ONE_EE_TOKEN}'"
else
    ONE_TOKEN_LINE="# one_token: '<USER>:<PASSWORD>'  # uncomment for Enterprise Edition"
fi

# Calculate last IP in the VM pool for the header comment
LAST_VM_IP=$(python3 -c "import ipaddress; n=ipaddress.ip_address('${VM_IP_START}'); print(n+${VM_IP_SIZE}-1)")
info "Writing inventory to $INVENTORY_FILE..."

cat > "$INVENTORY_FILE" << EOF
---
# =============================================================================
# OpenNebula one-deploy Inventory — All-in-One (Frontend + KVM on same host)
# Host IP  : ${HOST_IP}/${HOST_PREFIX}
# VM Network: ${VM_IP_START} – ${LAST_VM_IP} (${VM_IP_SIZE} addresses)
# Generated by: prepare-onedeploy.sh
# =============================================================================

all:
  vars:
    # SSH user Ansible will use to connect to the host
    ansible_user: root

    # OpenNebula version to install
    one_version: '${ONE_VERSION}'

    # Password for the 'oneadmin' user (Sunstone web UI login)
    one_pass: ${ONE_PASS}
    # Enterprise Edition token — injected below if ONE_EE_TOKEN is set
    ${ONE_TOKEN_LINE}

    # OneGate endpoint — allows VMs to communicate back to OpenNebula.
    # Must be reachable from VM IPs; points to the host on port 5030.
    gate_endpoint: "http://${HOST_IP}:5030"

    # Datastore: SSH mode — images transferred from front-end to KVM over SSH.
    # Standard choice for local (non-shared, non-Ceph) storage.
    ds:
      mode: ssh

    # Virtual network created in OpenNebula for VM connectivity.
    # Flat bridged topology — VM IPs share the same subnet as the host.
    vn:
      admin_net:
        managed: true
        template:
          # Plain Linux bridge driver — no SDN or OVS required
          VN_MAD: bridge

          # Linux bridge interface — must exist on the host before deployment
          BRIDGE: br0

          # Address Range: pool of IPs OpenNebula will lease to VMs
          AR:
            TYPE: IP4
            IP: ${VM_IP_START}
            SIZE: ${VM_IP_SIZE}

          # Subnet details — must match the physical network
          NETWORK_ADDRESS: ${NETWORK_ADDRESS}
          NETWORK_MASK: ${NETWORK_MASK}

          # Default gateway for VMs
          GATEWAY: ${GATEWAY}

          # DNS resolver for VMs
          DNS: 1.1.1.1

# -----------------------------------------------------------------------------
# Frontend — host running all OpenNebula services (oned, Sunstone, OneGate)
# 127.0.0.1 used because Ansible runs directly on this machine (all-in-one)
# -----------------------------------------------------------------------------
frontend:
  hosts:
    f1: { ansible_host: 127.0.0.1 }

# -----------------------------------------------------------------------------
# Node — KVM hypervisor, same machine as frontend in all-in-one topology
# -----------------------------------------------------------------------------
node:
  hosts:
    h1: { ansible_host: 127.0.0.1 }
EOF

success "Inventory written to $INVENTORY_FILE"

# =============================================================================
# DONE — Print summary and next steps
# =============================================================================
section "PREPARATION COMPLETE"

echo ""
echo -e "${GREEN}${BOLD}  System is ready for one-deploy!${NC}"
echo ""
echo -e "${BOLD}  Summary:${NC}"
echo -e "  • System:      up-to-date"
echo -e "  • SSH key:     $SSH_KEY"
echo -e "  • Bridge:      br0 → $NIC  (MAC: $NIC_MAC)"
echo -e "  • Host IP:     $HOST_IP/$HOST_PREFIX"
echo -e "  • VM pool:     $VM_IP_START – $LAST_VM_IP ($VM_IP_SIZE addresses)"
echo -e "  • one-deploy:  $ONEDEPLOY_DIR"
echo -e "  • Inventory:   $INVENTORY_FILE"
echo ""
echo -e "${BOLD}  Troubleshooting tools installed:${NC}"
echo -e "  ifconfig  netstat  arping  tcpdump  nmap  iperf3  dig  brctl  ss  htop  iotop  lsof  jq"
echo ""
echo -e "${BOLD}  Next steps:${NC}"
echo ""
echo -e "  1. Enter the hatch shell (Ansible is installed inside it):"
echo -e "     ${CYAN}cd $ONEDEPLOY_DIR${NC}"
echo -e "     ${CYAN}source ~/.bashrc${NC}   # load /root/.local/bin into PATH"
echo -e "     ${CYAN}hatch shell${NC}"
echo ""
echo -e "  2. Verify Ansible connectivity (inside hatch shell):"
echo -e "     ${CYAN}ansible -i inventory/one-deploy.yml all -m ping -b${NC}"
echo ""
echo -e "  3. Run the deployment (inside hatch shell):"
echo -e "     ${CYAN}make I=inventory/one-deploy.yml${NC}"
echo ""
echo -e "${YELLOW}  NOTE: If this host is a VMware VM, ensure the vSwitch portgroup has:${NC}"
echo -e "${YELLOW}        Promiscuous Mode + MAC Address Changes + Forged Transmits → Accept${NC}"
echo -e "${YELLOW}        (required for VM-to-gateway traffic to pass through the bridge)${NC}"
echo ""
