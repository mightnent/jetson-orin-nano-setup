#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────────
# setup-jetson-base.sh — Generic Jetson Orin base provisioning
#
# Installs common prerequisites for ML / CV development on NVIDIA Jetson:
#   • JetPack 6.x  (CUDA 12.6, cuDNN, TensorRT)
#   • Python 3 tooling  (pip, venv, dev headers, system OpenCV + numpy)
#   • Docker Engine  (official APT repo, compose, buildx, log rotation)
#   • NVIDIA Container Toolkit  (nvidia runtime as default)
#   • NVM + Node.js LTS
#   • uv  (fast Python package manager)
#   • System libraries & utilities  (ffmpeg, nmap, nano, build-essential, etc.)
#   • jtop  (Jetson resource monitor)
#
# Tested on: Jetson Orin Nano 8 GB · JetPack 6.2 · L4T R36.5
#
# Usage:
#   sudo bash setup-jetson-base.sh          # full install
#   sudo bash setup-jetson-base.sh --dry    # print what would happen, skip changes
#
# This script is project-agnostic. It does NOT install any application code,
# Python project dependencies, or ML model weights.
# ──────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Flags ─────────────────────────────────────────────────────────────────────
DRY_RUN=false
[[ "${1:-}" == "--dry" ]] && DRY_RUN=true

# ── Colours / helpers ─────────────────────────────────────────────────────────
BOLD='\033[1m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
NC='\033[0m'

TOTAL_STEPS=9
STEP=0

step()  { STEP=$((STEP + 1)); echo -e "\n${BOLD}${CYAN}[${STEP}/${TOTAL_STEPS}]${NC} ${BOLD}$1${NC}"; }
info()  { echo -e "  ${GREEN}✓${NC} $1"; }
warn()  { echo -e "  ${YELLOW}⚠${NC} $1"; }
fail()  { echo -e "  ${RED}✗${NC} $1"; }

run() {
    # Execute a command, or just print it in dry-run mode.
    if $DRY_RUN; then
        echo -e "  ${YELLOW}[dry]${NC} $*"
    else
        "$@"
    fi
}

# ── 0  Pre-flight checks ─────────────────────────────────────────────────────
step "Pre-flight checks"

if [[ "$(uname -m)" != "aarch64" ]]; then
    fail "This script targets aarch64 (Jetson). Detected: $(uname -m)"
    exit 1
fi
info "Architecture: aarch64"

if [[ $EUID -ne 0 ]]; then
    fail "Please run with sudo:  sudo bash $0"
    exit 1
fi
info "Running as root"

if [[ -f /etc/nv_tegra_release ]]; then
    info "Tegra: $(head -1 /etc/nv_tegra_release)"
else
    warn "/etc/nv_tegra_release not found — this may not be a Jetson device"
fi

$DRY_RUN && warn "Dry-run mode — no changes will be made"

# ── 1  System update ─────────────────────────────────────────────────────────
step "Updating package lists & upgrading installed packages"
run apt-get update -y
run apt-get upgrade -y
info "System packages up to date"

# ── 2  JetPack (CUDA, cuDNN, TensorRT) ───────────────────────────────────────
step "Installing JetPack (CUDA toolkit, cuDNN, TensorRT)"
if dpkg -l nvidia-jetpack &>/dev/null; then
    JP_VER=$(dpkg-query -W -f='${Version}' nvidia-jetpack 2>/dev/null || echo "unknown")
    info "nvidia-jetpack already installed (${JP_VER}) — skipping"
else
    run apt-get install -y nvidia-jetpack
    info "nvidia-jetpack installed"
fi

# ── 3  Core system packages ──────────────────────────────────────────────────
step "Installing core system packages"
PACKAGES=(
    # Python
    python3-pip
    python3-venv
    python3-dev
    python3-opencv          # GStreamer + HW codec support
    python3-numpy
    # Media / Vision
    ffmpeg
    libgl1
    libglib2.0-0
    # Build toolchain
    build-essential
    pkg-config
    cmake
    # Utilities
    curl
    wget
    git
    nano
    nmap
    ca-certificates
    gnupg
    lsb-release
)

echo "  Packages: ${PACKAGES[*]}"
run apt-get install -y --no-install-recommends "${PACKAGES[@]}"
info "Core system packages installed"

# ── 4  Docker Engine (official APT repo) ─────────────────────────────────────
step "Installing Docker Engine"
if command -v docker &>/dev/null; then
    info "Docker already installed — $(docker --version)"
else
    echo "  Removing old / conflicting Docker packages..."
    # Silently remove any legacy packages; ok if none are installed.
    for pkg in docker.io docker-compose docker-compose-v2 docker-doc \
               podman-docker containerd runc; do
        dpkg -l "$pkg" &>/dev/null && run apt-get remove -y "$pkg" || true
    done

    echo "  Adding Docker official GPG key & APT repository..."
    run install -m 0755 -d /etc/apt/keyrings
    run bash -c 'curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        -o /etc/apt/keyrings/docker.asc && chmod a+r /etc/apt/keyrings/docker.asc'

    # Determine the Ubuntu codename for the APT source.
    CODENAME=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
    run bash -c "cat > /etc/apt/sources.list.d/docker.sources <<SRCEOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${CODENAME}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
SRCEOF"

    run apt-get update -y
    run apt-get install -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
    info "Docker installed — $(docker --version 2>/dev/null || echo 'check after reboot')"
fi

# Enable services
run systemctl enable --now docker.service
run systemctl enable --now containerd.service
info "docker.service + containerd.service enabled"

# Add the invoking (non-root) user to the docker group
if [[ -n "${SUDO_USER:-}" ]]; then
    run groupadd -f docker
    run usermod -aG docker "$SUDO_USER"
    info "Added user '${SUDO_USER}' to docker group (re-login required)"
fi

# Configure log rotation to prevent disk fill-up
DAEMON_JSON="/etc/docker/daemon.json"
if [[ ! -f "$DAEMON_JSON" ]] || ! grep -q log-driver "$DAEMON_JSON" 2>/dev/null; then
    echo "  Configuring Docker log rotation..."
    run bash -c "cat > ${DAEMON_JSON} <<DJEOF
{
  \"log-driver\": \"json-file\",
  \"log-opts\": {
    \"max-size\": \"10m\",
    \"max-file\": \"3\"
  }
}
DJEOF"
    run systemctl restart docker
    info "Docker log rotation configured (10 MB × 3 files)"
else
    info "Docker daemon.json already has log config — skipping"
fi

# ── 5  NVIDIA Container Toolkit ──────────────────────────────────────────────
step "Installing NVIDIA Container Toolkit"
if command -v nvidia-ctk &>/dev/null; then
    info "nvidia-ctk already present — $(nvidia-ctk --version 2>&1 | tail -1)"
else
    echo "  Adding NVIDIA Container Toolkit APT repository..."
    run bash -c '
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
            | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
            | sed "s|deb https://|deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://|" \
            | tee /etc/apt/sources.list.d/nvidia-container-toolkit.list > /dev/null
        apt-get update -y
        apt-get install -y nvidia-container-toolkit
    '
    info "nvidia-container-toolkit installed"
fi

echo "  Configuring Docker to use nvidia runtime..."
run nvidia-ctk runtime configure --runtime=docker
run systemctl restart docker
info "Docker nvidia runtime configured"

# ── 6  NVM + Node.js LTS ─────────────────────────────────────────────────────
step "Installing NVM + Node.js LTS"
TARGET_USER="${SUDO_USER:-root}"
TARGET_HOME=$(eval echo "~${TARGET_USER}")
NVM_DIR="${TARGET_HOME}/.nvm"

if [[ -s "${NVM_DIR}/nvm.sh" ]]; then
    info "NVM already installed at ${NVM_DIR}"
else
    echo "  Installing NVM for user '${TARGET_USER}'..."
    # Run the installer as the target user so files are owned correctly.
    run sudo -u "${TARGET_USER}" bash -c \
        'curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.4/install.sh | bash'
    info "NVM installed at ${NVM_DIR}"
fi

# Install Node LTS via NVM (as the target user)
if sudo -u "${TARGET_USER}" bash -c "source ${NVM_DIR}/nvm.sh && command -v node" &>/dev/null; then
    NODE_VER=$(sudo -u "${TARGET_USER}" bash -c "source ${NVM_DIR}/nvm.sh && node --version" 2>/dev/null)
    info "Node.js already installed (${NODE_VER})"
else
    echo "  Installing Node.js LTS..."
    run sudo -u "${TARGET_USER}" bash -c "source ${NVM_DIR}/nvm.sh && nvm install --lts"
    NODE_VER=$(sudo -u "${TARGET_USER}" bash -c "source ${NVM_DIR}/nvm.sh && node --version" 2>/dev/null || echo "check after re-login")
    info "Node.js LTS installed (${NODE_VER})"
fi

# ── 7  uv (Python package manager) ──────────────────────────────────────────
step "Installing uv (fast Python package manager)"
if sudo -u "${TARGET_USER}" bash -c 'command -v uv' &>/dev/null; then
    UV_VER=$(sudo -u "${TARGET_USER}" bash -c 'uv --version' 2>/dev/null || echo "installed")
    info "uv already installed (${UV_VER})"
else
    run sudo -u "${TARGET_USER}" bash -c 'curl -LsSf https://astral.sh/uv/install.sh | sh'
    info "uv installed"
fi

# ── 8  jtop (Jetson resource monitor) ────────────────────────────────────────
step "Installing jtop (Jetson system monitor)"
if command -v jtop &>/dev/null; then
    info "jtop already installed"
else
    run pip3 install --no-cache-dir jetson-stats
    info "jtop installed — run 'jtop' to monitor GPU / CPU / RAM"
fi

# ── 9  Verification ──────────────────────────────────────────────────────────
step "Verifying installation"

echo ""
# JetPack
JP_VER=$(dpkg-query -W -f='${Version}' nvidia-jetpack 2>/dev/null || echo "NOT FOUND")
info "JetPack          : ${JP_VER}"

# CUDA
if command -v nvcc &>/dev/null; then
    CUDA_VER=$(nvcc --version 2>&1 | grep -oP 'release \K[0-9.]+')
    info "CUDA (nvcc)      : ${CUDA_VER}"
elif [[ -f /usr/local/cuda/version.json ]]; then
    CUDA_VER=$(python3 -c "import json,pathlib; print(json.loads(pathlib.Path('/usr/local/cuda/version.json').read_text())['cuda']['version'])" 2>/dev/null || echo "present")
    info "CUDA (version.json): ${CUDA_VER}"
else
    warn "CUDA             : nvcc not in PATH (libraries may still be available via JetPack)"
fi

# Python
info "Python           : $(python3 --version 2>&1)"

# pip
info "pip              : $(pip3 --version 2>&1 | awk '{print $2}')"

# OpenCV
CV_VER=$(python3 -c "import cv2; print(cv2.__version__)" 2>/dev/null || echo "NOT FOUND")
info "OpenCV (system)  : ${CV_VER}"

# Docker
if command -v docker &>/dev/null; then
    info "Docker           : $(docker --version 2>&1)"
else
    warn "Docker           : not found"
fi

# NVIDIA runtime
if docker info 2>/dev/null | grep -qi nvidia; then
    info "Docker nvidia RT : available"
else
    warn "Docker nvidia RT : not detected (may need reboot)"
fi

# nvidia-ctk
if command -v nvidia-ctk &>/dev/null; then
    info "nvidia-ctk       : $(nvidia-ctk --version 2>&1 | tail -1)"
fi

# jtop
if command -v jtop &>/dev/null; then
    info "jtop             : installed"
fi

# Node.js
NODE_VER=$(sudo -u "${TARGET_USER}" bash -c "source ${NVM_DIR}/nvm.sh 2>/dev/null && node --version" 2>/dev/null || echo "NOT FOUND")
info "Node.js          : ${NODE_VER}"

# uv
UV_VER=$(sudo -u "${TARGET_USER}" bash -c 'uv --version' 2>/dev/null || echo "NOT FOUND")
info "uv               : ${UV_VER}"

# nmap
if command -v nmap &>/dev/null; then
    info "nmap             : $(nmap --version 2>&1 | head -1)"
fi

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════════════${NC}"
echo -e "${GREEN}${BOLD}  Jetson base setup complete!${NC}"
echo -e "${GREEN}${BOLD}══════════════════════════════════════════════════════════════${NC}"
echo ""
echo -e "Recommended next steps:"
echo -e "  ${BOLD}1.${NC} Reboot:  ${CYAN}sudo reboot${NC}"
echo -e "  ${BOLD}2.${NC} Verify Docker GPU access after reboot:"
echo -e "     ${CYAN}docker run --rm --runtime nvidia nvcr.io/nvidia/l4t-base:r36.2.0 cat /etc/nv_tegra_release${NC}"
echo -e "  ${BOLD}3.${NC} Monitor resources:  ${CYAN}jtop${NC}"
echo ""
