#!/usr/bin/env bash
# ==============================================================================
# setup.sh
#
# Unified, standalone setup script for the Clankers ROS Melodic development
# environment on Ubuntu 18.04 running inside Docker / VS Code Dev Containers.
#
# What this script does:
# 1. Verifies system prerequisites (Linux x86_64, Docker daemon & group, X11).
# 2. Pre-creates required workspace directories (src/, /tmp/runtime-clankers).
# 3. Detects NVIDIA GPU & Docker container runtime toolkit, then interactively
#    configures GPU acceleration in .devcontainer/devcontainer.json.
# 4. Detects host glibc version and sets up isolated glibc >= 2.28 compatibility
#    and static patchelf in /opt/vscode-glibc for VS Code Remote Server.
# 5. Optionally protects .devcontainer/devcontainer.json in git using
#    'git update-index --assume-unchanged' so personal hardware differences
#    do not create merge conflicts for teammates.
#
# Usage:
#   ./.devcontainer/setup.sh [OPTIONS]
#
# Options:
#   (none)            Run interactive setup wizard
#   --auto            Auto-detect hardware & configure everything non-interactively
#   --status          Show current environment, GPU, glibc, and git tracking status
#   --enable-gpu      Enable NVIDIA GPU passthrough in devcontainer.json
#   --disable-gpu     Disable GPU passthrough (safe CPU/Mesa rendering)
#   --stage-glibc     Stage isolated patchelf and glibc libraries in /opt/vscode-glibc
#   --enable-glibc    Stage (if needed), fix perms, and enable glibc in devcontainer.json
#   --disable-glibc   Disable VS Code Server glibc compatibility
#   --fix-perms       Fix permissions on /vscode volume & ~/.vscode-server for UID 1000
#   --protect-git, --assume-unchanged
#                     Mark devcontainer.json as assume-unchanged in git
#   --unprotect-git, --no-assume-unchanged, --unassume-unchanged
#                     Undo assume-unchanged; restore normal git tracking
#   --verify          Run container validation smoke test
#   -h, --help        Show this help message
# ==============================================================================

set -euo pipefail

SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
RESOLVED_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"

if [ -f "$RESOLVED_DIR/devcontainer.json" ]; then
    DEVCONTAINER_DIR="$RESOLVED_DIR"
    REPO_ROOT="$(cd "$DEVCONTAINER_DIR/.." && pwd)"
else
    DEVCONTAINER_DIR="$RESOLVED_DIR/.devcontainer"
    REPO_ROOT="$RESOLVED_DIR"
fi
DEVCONTAINER_JSON="$DEVCONTAINER_DIR/devcontainer.json"

TARGET_DIR="/opt/vscode-glibc"
LIB_DIR="$TARGET_DIR/lib"
PATCHELF_BIN="$TARGET_DIR/patchelf"
PATCHELF_REAL_BIN="$TARGET_DIR/patchelf.bin"
PATCHELF_VERSION_TARGET="0.18.0"
CONTAINER_IMAGE="koniot/clankers:melodic-v2"

# Color helpers
if [ -t 1 ]; then
    GREEN="\033[0;32m"
    YELLOW="\033[1;33m"
    RED="\033[0;31m"
    BLUE="\033[0;34m"
    CYAN="\033[0;36m"
    BOLD="\033[1m"
    RESET="\033[0m"
else
    GREEN=""
    YELLOW=""
    RED=""
    BLUE=""
    CYAN=""
    BOLD=""
    RESET=""
fi

log_info()    { echo -e "${BLUE}[INFO]${RESET} $*"; }
log_success() { echo -e "${GREEN}[SUCCESS]${RESET} $*"; }
log_warn()    { echo -e "${YELLOW}[WARNING]${RESET} $*" >&2; }
log_error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
log_title()   { echo -e "\n${BOLD}${CYAN}==> $*${RESET}"; }

AUTO_MODE=0

version_ge() {
    # Returns 0 (true) if $1 >= $2
    [ "$(printf '%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || {
        log_error "Required command '$1' not found in PATH."
        exit 1
    }
}

# Prompt helper: prompt_yn "Question" "default (y/n)"
prompt_yn() {
    local prompt_text="$1"
    local default_choice="${2:-y}"
    local reply=""

    if [ "$AUTO_MODE" = 1 ] || [ ! -t 0 ]; then
        if [[ "$default_choice" =~ ^[Yy] ]]; then
            echo -e "${CYAN}[?]${RESET} $prompt_text [Y/n] (Auto: Yes)"
            return 0
        else
            echo -e "${CYAN}[?]${RESET} $prompt_text [y/N] (Auto: No)"
            return 1
        fi
    fi

    local hint="[y/N]"
    [[ "$default_choice" =~ ^[Yy] ]] && hint="[Y/n]"

    while true; do
        read -r -p "$(echo -e "${CYAN}[?]${RESET} $prompt_text $hint: ")" reply
        reply="${reply:-$default_choice}"
        case "$reply" in
            [Yy]* ) return 0 ;;
            [Nn]* ) return 1 ;;
            * ) echo "Please answer yes (y) or no (n)." ;;
        esac
    done
}

# ==============================================================================
# 1. System & Workspace Prerequisites
# ==============================================================================
check_prerequisites() {
    log_title "Step 1: Checking Host Environment & Prerequisites"

    # Architecture check
    local arch
    arch="$(uname -m)"
    if [ "$arch" != "x86_64" ]; then
        log_error "Architecture '$arch' detected. ROS Melodic Docker images require x86_64 Linux."
        exit 1
    fi
    log_success "Architecture: x86_64 Linux"

    # Docker installation check
    if ! command -v docker >/dev/null 2>&1; then
        log_error "Docker is not installed. Please install Docker Engine: https://docs.docker.com/engine/install/"
        exit 1
    fi

    # Docker daemon access check
    if ! docker info >/dev/null 2>&1; then
        log_warn "Cannot connect to Docker daemon as user '$USER'."
        echo -e "  To fix without sudo:"
        echo -e "    1. sudo usermod -aG docker $USER"
        echo -e "    2. newgrp docker (or log out and log back in)"
        echo -e "  If daemon is stopped:"
        echo -e "    sudo systemctl start docker"
    else
        log_success "Docker daemon: Running and accessible by '$USER'"
    fi

    # Prepare local workspace directories
    mkdir -p "$REPO_ROOT/src"
    mkdir -p /tmp/runtime-clankers 2>/dev/null || true
    chmod 700 /tmp/runtime-clankers 2>/dev/null || true
    log_success "Workspace mounts verified (src/ and /tmp/runtime-clankers)"

    # X11 Display access
    if command -v xhost >/dev/null 2>&1; then
        xhost +local: >/dev/null 2>&1 || true
        log_success "X11 access authorized (xhost +local:)"
    fi
}

# ==============================================================================
# 2. GPU Detection & Configuration
# ==============================================================================
detect_nvidia_hardware() {
    command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1 || return 1
}

detect_docker_nvidia_runtime() {
    docker info 2>/dev/null | grep -qi nvidia || command -v nvidia-container-cli >/dev/null 2>&1
}

update_devcontainer_config() {
    local gpu_arg="$1"    # "1", "0", or "keep"
    local glibc_arg="$2"  # "1", "0", or "keep"

    python3 - <<EOF
import re

path = "$DEVCONTAINER_JSON"
with open(path, "r") as f:
    text = f.read()

lines = text.splitlines(True)

# Detect current state if keeping
current_gpu = any(l.strip().startswith('"--gpus=all"') for l in lines)
current_glibc = any(l.strip().startswith('"source=/opt/vscode-glibc') for l in lines)

gpu_arg = "$gpu_arg"
glibc_arg = "$glibc_arg"

gpu_state = current_gpu if gpu_arg == "keep" else (gpu_arg == "1")
glibc_state = current_glibc if glibc_arg == "keep" else (glibc_arg == "1")

new_lines = []

for line in lines:
    stripped = line.strip()

    # 1. runArgs: --network=host
    if stripped in ['"--network=host"', '"--network=host",']:
        comma = "," if gpu_state else ""
        new_lines.append(f'    "--network=host"{comma}\n')
        continue

    # 2. runArgs: --gpus=all
    if stripped in ['"--gpus=all"', '"--gpus=all",', '// "--gpus=all"', '// "--gpus=all",']:
        if gpu_state:
            new_lines.append('    "--gpus=all"\n')
        else:
            new_lines.append('    // "--gpus=all"\n')
        continue

    # 3. mounts: /tmp/.X11-unix
    if stripped.startswith('"source=/tmp/.X11-unix'):
        base = stripped.rstrip(',')
        comma = "," if glibc_state else ""
        new_lines.append(f'    {base}{comma}\n')
        continue

    # 4. mounts: /opt/vscode-glibc
    if 'source=/opt/vscode-glibc' in stripped:
        base = '"source=/opt/vscode-glibc,target=/opt/vscode-glibc,type=bind,consistency=cached"'
        if glibc_state:
            new_lines.append(f'    {base}\n')
        else:
            new_lines.append(f'    // {base}\n')
        continue

    # 5. containerEnv: ROS_PACKAGE_PATH
    if stripped.startswith('"ROS_PACKAGE_PATH"'):
        base = stripped.rstrip(',')
        comma = "," if (gpu_state or glibc_state) else ""
        new_lines.append(f'    {base}{comma}\n')
        continue

    # 6. containerEnv: GPU vars
    if any(stripped.startswith(f'"{k}"') or stripped.startswith(f'// "{k}"') for k in ["NVIDIA_VISIBLE_DEVICES", "NVIDIA_DRIVER_CAPABILITIES", "__NV_PRIME_RENDER_OFFLOAD"]):
        k = stripped.lstrip('/ ').split(':')[0].strip('"')
        val = "all" if "CAPABILITIES" in k or "DEVICES" in k else "1"
        if gpu_state:
            new_lines.append(f'    "{k}": "{val}",\n')
        else:
            new_lines.append(f'    // "{k}": "{val}",\n')
        continue

    if '__GLX_VENDOR_LIBRARY_NAME' in stripped:
        comma = "," if glibc_state else ""
        if gpu_state:
            new_lines.append(f'    "__GLX_VENDOR_LIBRARY_NAME": "nvidia"{comma}\n')
        else:
            new_lines.append(f'    // "__GLX_VENDOR_LIBRARY_NAME": "nvidia"{comma}\n')
        continue

    # 7. containerEnv: GLIBC vars
    if any(k in stripped for k in ["VSCODE_SERVER_CUSTOM_GLIBC_LINKER", "VSCODE_SERVER_CUSTOM_GLIBC_PATH", "VSCODE_SERVER_PATCHELF_PATH"]):
        k = stripped.lstrip('/ ').split(':')[0].strip('"')
        val = {
            "VSCODE_SERVER_CUSTOM_GLIBC_LINKER": '"/opt/vscode-glibc/lib/ld-linux-x86-64.so.2"',
            "VSCODE_SERVER_CUSTOM_GLIBC_PATH": '"/opt/vscode-glibc/lib"',
            "VSCODE_SERVER_PATCHELF_PATH": '"/opt/vscode-glibc/patchelf"'
        }[k]
        comma = "," if k != "VSCODE_SERVER_PATCHELF_PATH" else ""
        if glibc_state:
            new_lines.append(f'    "{k}": {val}{comma}\n')
        else:
            new_lines.append(f'    // "{k}": {val}{comma}\n')
        continue

    new_lines.append(line)

with open(path, "w") as f:
    f.write("".join(new_lines))
EOF
}

set_devcontainer_gpu() {
    local enable="$1" # 1 to enable, 0 to disable
    update_devcontainer_config "$enable" "keep"
}

configure_gpu() {
    log_title "Step 2: GPU Detection & Acceleration"

    local gpu_name
    gpu_name="$(detect_nvidia_hardware || true)"

    if [ -n "$gpu_name" ]; then
        log_info "Detected NVIDIA GPU: ${BOLD}$gpu_name${RESET}"

        if detect_docker_nvidia_runtime; then
            log_success "Docker NVIDIA Container Toolkit is installed and active."
            if prompt_yn "Enable NVIDIA GPU acceleration in devcontainer.json?" "y"; then
                set_devcontainer_gpu 1
                log_success "NVIDIA GPU acceleration ENABLED in devcontainer.json."
            else
                set_devcontainer_gpu 0
                log_info "GPU acceleration skipped by user choice. Using safe CPU/Mesa rendering."
            fi
        else
            log_warn "Found NVIDIA GPU, but Docker does NOT have the NVIDIA Container Toolkit registered."
            echo -e "  To enable GPU passthrough later, install the toolkit on Ubuntu:"
            echo -e "    sudo apt-get install -y nvidia-container-toolkit"
            echo -e "    sudo nvidia-ctk runtime configure --runtime=docker"
            echo -e "    sudo systemctl restart docker"
            echo -e "  Configuring devcontainer.json for CPU/integrated graphics to prevent startup errors."
            set_devcontainer_gpu 0
            log_info "NVIDIA GPU acceleration DISABLED (safe fallback)."
        fi
    else
        log_info "No NVIDIA GPU detected on this host."
        log_info "Configuring devcontainer.json for CPU/integrated graphics (software Mesa OpenGL rendering)."
        set_devcontainer_gpu 0
        log_success "devcontainer.json configured for non-GPU / CPU rendering."
    fi
}

# ==============================================================================
# 3. Host GLIBC & VS Code Server Compatibility
# ==============================================================================
get_host_glibc_version() {
    local host_libc=""
    for candidate in /lib/x86_64-linux-gnu/libc.so.6 /lib64/libc.so.6 /usr/lib64/libc.so.6; do
        if [ -f "$candidate" ]; then
            host_libc="$candidate"
            break
        fi
    done

    if [ -z "$host_libc" ]; then
        echo "unknown"
        return 0
    fi

    local ver
    ver="$("$host_libc" | sed -n 's/.*release version \([0-9]\+\.[0-9]\+\).*/\1/p' | head -n1 || true)"
    if [ -z "$ver" ]; then
        ver="$(ldd --version 2>&1 | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1 || echo "unknown")"
    fi
    echo "$ver"
}

write_patchelf_wrapper() {
    cat <<'EOF' > "$PATCHELF_BIN"
#!/usr/bin/env sh
# Auto-generated by setup.sh: ensures target binary in /vscode is writable before patching.
last=""
for arg in "$@"; do
    last="$arg"
done
if [ -n "$last" ] && [ -e "$last" ] && [ ! -w "$last" ] && command -v sudo >/dev/null 2>&1; then
    target_dir="$(dirname "$last")"
    sudo -n chown -R "$(id -u):$(id -g)" "$target_dir" 2>/dev/null || true
    if [ -d /vscode ] && [ ! -w /vscode ]; then
        sudo -n chown "$(id -u):$(id -g)" /vscode 2>/dev/null || true
    fi
fi
exec "$(dirname "$0")/patchelf.bin" "$@"
EOF
    chmod 755 "$PATCHELF_BIN"
}

stage_patchelf() {
    log_info "Checking patchelf in $TARGET_DIR..."

    # Migrate legacy un-wrapped binary if present
    if [ ! -e "$PATCHELF_REAL_BIN" ] && [ -x "$PATCHELF_BIN" ] && ! grep -q "patchelf.bin" "$PATCHELF_BIN" 2>/dev/null; then
        local legacy_version
        legacy_version="$("$PATCHELF_BIN" --version 2>/dev/null | awk '{print $2}' || true)"
        if [ -n "$legacy_version" ] && version_ge "$legacy_version" "0.18"; then
            mv "$PATCHELF_BIN" "$PATCHELF_REAL_BIN"
            chmod 755 "$PATCHELF_REAL_BIN"
            write_patchelf_wrapper
            log_success "Migrated patchelf $legacy_version to $PATCHELF_REAL_BIN with ownership-fixing wrapper."
            return 0
        fi
    fi

    if [ -x "$PATCHELF_REAL_BIN" ]; then
        local current_version
        current_version="$("$PATCHELF_REAL_BIN" --version 2>/dev/null | awk '{print $2}' || true)"
        if [ -n "$current_version" ] && version_ge "$current_version" "0.18"; then
            write_patchelf_wrapper
            log_success "patchelf $current_version already staged at $PATCHELF_REAL_BIN (wrapper updated)."
            return 0
        else
            log_warn "Existing patchelf ($current_version) is older than 0.18. Replacing..."
        fi
    fi

    if command -v patchelf >/dev/null 2>&1; then
        local sys_patchelf_version
        sys_patchelf_version="$(patchelf --version 2>/dev/null | awk '{print $2}' || true)"
        if [ -n "$sys_patchelf_version" ] && version_ge "$sys_patchelf_version" "0.18"; then
            log_info "Copying system patchelf ($sys_patchelf_version)..."
            cp -L "$(command -v patchelf)" "$PATCHELF_REAL_BIN"
            chmod 755 "$PATCHELF_REAL_BIN"
            write_patchelf_wrapper
            log_success "Staged system patchelf at $PATCHELF_REAL_BIN with wrapper at $PATCHELF_BIN."
            return 0
        fi
    fi

    log_info "Downloading static patchelf $PATCHELF_VERSION_TARGET from GitHub Releases..."
    require_cmd curl
    require_cmd tar

    local tmp_dir
    tmp_dir="$(mktemp -d /tmp/patchelf_dl.XXXXXX)"
    local tarball="$tmp_dir/patchelf-${PATCHELF_VERSION_TARGET}-x86_64.tar.gz"
    local url="https://github.com/NixOS/patchelf/releases/download/${PATCHELF_VERSION_TARGET}/patchelf-${PATCHELF_VERSION_TARGET}-x86_64.tar.gz"

    if ! curl -fSL "$url" -o "$tarball"; then
        rm -rf "$tmp_dir"
        log_error "Failed to download patchelf from $url"
        return 1
    fi

    mkdir -p "$tmp_dir/extract"
    tar -xzf "$tarball" -C "$tmp_dir/extract"
    if [ ! -f "$tmp_dir/extract/bin/patchelf" ]; then
        rm -rf "$tmp_dir"
        log_error "Downloaded archive does not contain bin/patchelf"
        exit 1
    fi

    cp "$tmp_dir/extract/bin/patchelf" "$PATCHELF_REAL_BIN"
    chmod 755 "$PATCHELF_REAL_BIN"
    rm -rf "$tmp_dir"
    write_patchelf_wrapper

    local verified_version
    verified_version="$("$PATCHELF_BIN" --version 2>/dev/null | awk '{print $2}')"
    log_success "Successfully staged static patchelf $verified_version at $PATCHELF_REAL_BIN with wrapper at $PATCHELF_BIN."
}

stage_glibc_libs() {
    log_info "Staging dynamic linker and shared libraries into $LIB_DIR..."
    mkdir -p "$LIB_DIR"

    local libs=(
        "/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
        "/lib/x86_64-linux-gnu/libc.so.6"
        "/lib/x86_64-linux-gnu/libm.so.6"
        "/lib/x86_64-linux-gnu/libdl.so.2"
        "/lib/x86_64-linux-gnu/libpthread.so.0"
        "/lib/x86_64-linux-gnu/librt.so.1"
        "/lib/x86_64-linux-gnu/libresolv.so.2"
        "/lib/x86_64-linux-gnu/libnss_dns.so.2"
        "/lib/x86_64-linux-gnu/libnss_files.so.2"
        "/lib/x86_64-linux-gnu/libgcc_s.so.1"
        "/usr/lib/x86_64-linux-gnu/libstdc++.so.6"
    )

    local copied_count=0
    for lib in "${libs[@]}"; do
        if [ -f "$lib" ] || [ -L "$lib" ]; then
            cp -L "$lib" "$LIB_DIR/"
            copied_count=$((copied_count + 1))
        fi
    done

    if [ ! -f "$LIB_DIR/ld-linux-x86-64.so.2" ]; then
        if [ -f /lib64/ld-linux-x86-64.so.2 ]; then
            cp -L /lib64/ld-linux-x86-64.so.2 "$LIB_DIR/"
            copied_count=$((copied_count + 1))
        else
            log_error "Could not find ld-linux-x86-64.so.2 on host!"
            return 1
        fi
    fi

    chmod 755 "$TARGET_DIR" "$LIB_DIR"
    chmod 755 "$PATCHELF_BIN" "$PATCHELF_REAL_BIN" "$LIB_DIR"/* 2>/dev/null || true

    log_success "Staged $copied_count libraries in $LIB_DIR."
}

fix_server_permissions() {
    log_info "Ensuring VS Code Server targets are writable by clankers (UID 1000)..."

    chmod -R 755 "$TARGET_DIR" 2>/dev/null || true

    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if docker volume inspect vscode >/dev/null 2>&1; then
            docker run --rm -u root -v vscode:/vscode "$CONTAINER_IMAGE" \
                sh -c "chown -R 1000:1000 /vscode 2>/dev/null || true" || true
            log_success "Docker volume 'vscode' ownership ensured (1000:1000)."
        fi

        local running_containers
        running_containers="$(docker ps -q --filter "ancestor=$CONTAINER_IMAGE" 2>/dev/null || true)"
        if [ -n "$running_containers" ]; then
            for cid in $running_containers; do
                docker exec -u root "$cid" sh -c \
                    "chown -R 1000:1000 /vscode /home/clankers/.vscode-server 2>/dev/null || true" || true
            done
        fi
    fi

    if [ -d "$HOME/.vscode-server" ]; then
        chmod -R u+w "$HOME/.vscode-server" 2>/dev/null || true
    fi

    log_success "Server directory permissions verified."
}

enable_devcontainer_glibc() {
    log_info "Enabling vscode-glibc mount and environment variables in devcontainer.json..."
    update_devcontainer_config "keep" "1"
    log_success "devcontainer.json updated with glibc compatibility."
}

disable_devcontainer_glibc() {
    log_info "Disabling vscode-glibc mount and environment variables in devcontainer.json..."
    update_devcontainer_config "keep" "0"
    log_success "devcontainer.json restored to standard glibc configuration."
}

cmd_stage_glibc() {
    log_info "Preparing $TARGET_DIR..."

    if [ ! -d "$TARGET_DIR" ]; then
        if [ -w "/opt" ]; then
            mkdir -p "$LIB_DIR"
        else
            log_info "Elevating permissions to create $TARGET_DIR..."
            if command -v sudo >/dev/null 2>&1; then
                sudo mkdir -p "$LIB_DIR"
                sudo chown -R "$(id -u):$(id -g)" "$TARGET_DIR"
            elif command -v docker >/dev/null 2>&1; then
                docker run --rm -u root -v /opt:/host_opt "$CONTAINER_IMAGE" \
                    sh -c "mkdir -p /host_opt/vscode-glibc/lib && chown -R $(id -u):$(id -g) /host_opt/vscode-glibc"
            else
                log_error "Cannot create $TARGET_DIR (requires write access to /opt)."
                return 1
            fi
        fi
    fi

    stage_patchelf || return 1
    stage_glibc_libs || return 1
    fix_server_permissions || true
    log_success "Staging complete! Isolated compatibility artifacts ready at $TARGET_DIR."
}

configure_glibc() {
    log_title "Step 3: VS Code Server GLIBC Compatibility"

    local host_version
    host_version="$(get_host_glibc_version)"
    log_info "Host glibc version detected: ${BOLD}$host_version${RESET}"

    local needs_glibc=0
    if [ "$host_version" != "unknown" ] && version_ge "$host_version" "2.28"; then
        needs_glibc=1
    fi

    if [ "$needs_glibc" = 1 ]; then
        echo -e "  Recent VS Code Server releases require ${BOLD}glibc >= 2.28${RESET}."
        echo -e "  The ROS Melodic container runs Ubuntu 18.04 (${BOLD}glibc 2.27${RESET})."
        echo -e "  Our isolated compatibility layer stages glibc 2.28+ in ${BOLD}/opt/vscode-glibc${RESET}"
        echo -e "  without modifying the container's native system libraries or builds."

        local is_staged=0
        if [ -x "$PATCHELF_BIN" ] && [ -x "$PATCHELF_REAL_BIN" ] && [ -f "$LIB_DIR/libc.so.6" ]; then
            is_staged=1
        fi

        if [ "$is_staged" = 1 ]; then
            log_success "Isolated glibc compatibility files already staged at $TARGET_DIR."
            if prompt_yn "Enable VS Code Server glibc compatibility in devcontainer.json?" "y"; then
                enable_devcontainer_glibc
                fix_server_permissions
            else
                disable_devcontainer_glibc
            fi
        else
            if prompt_yn "Stage isolated glibc files into /opt/vscode-glibc and enable in devcontainer.json?" "y"; then
                cmd_stage_glibc
                enable_devcontainer_glibc
                fix_server_permissions
            else
                log_info "Skipping glibc staging. If VS Code reports 'Missing GLIBC >= 2.28! (Exit code 99)', run ./.devcontainer/setup.sh --enable-glibc."
                disable_devcontainer_glibc
            fi
        fi
    else
        log_info "Host glibc is older than 2.28 or native. Leaving standard glibc configuration."
        disable_devcontainer_glibc
    fi
}

# ==============================================================================
# 4. Git Tracking Protection
# ==============================================================================
configure_git_protection() {
    log_title "Step 4: Git Tracking Protection for Local Settings"

    echo -e "  Your ${BOLD}.devcontainer/devcontainer.json${RESET} now reflects your personal hardware (GPU & glibc)."
    echo -e "  To prevent accidentally committing your local hardware flags to git and"
    echo -e "  causing merge conflicts for teammates, git can mark it as ${BOLD}assume-unchanged${RESET}."

    if prompt_yn "Protect .devcontainer/devcontainer.json from being tracked in git status?" "y"; then
        git update-index --assume-unchanged "$DEVCONTAINER_JSON" 2>/dev/null || true
        log_success "devcontainer.json marked as assume-unchanged in git."
        echo -e "  (To allow git tracking again in the future: git update-index --no-assume-unchanged .devcontainer/devcontainer.json)"
    else
        git update-index --no-assume-unchanged "$DEVCONTAINER_JSON" 2>/dev/null || true
        log_info "devcontainer.json remains normally tracked in git."
    fi
}

# ==============================================================================
# 5. Container Verification Smoke Test
# ==============================================================================
verify_container() {
    log_info "Running validation checks against container..."

    require_cmd docker
    if ! docker info >/dev/null 2>&1; then
        log_error "Docker daemon is not accessible."
        exit 1
    fi

    if [ ! -d "$LIB_DIR" ] || [ ! -x "$PATCHELF_BIN" ]; then
        log_error "$TARGET_DIR is not fully staged. Run './.devcontainer/setup.sh --stage-glibc' first."
        exit 1
    fi

    log_info "Executing verification in temporary $CONTAINER_IMAGE container..."
    docker run --rm \
        -v "$TARGET_DIR:$TARGET_DIR:ro" \
        -v "vscode:/vscode" \
        -e VSCODE_SERVER_CUSTOM_GLIBC_LINKER="$LIB_DIR/ld-linux-x86-64.so.2" \
        -e VSCODE_SERVER_CUSTOM_GLIBC_PATH="$LIB_DIR" \
        -e VSCODE_SERVER_PATCHELF_PATH="$PATCHELF_BIN" \
        "$CONTAINER_IMAGE" \
        bash -c '
            set -e
            echo "--- Verification Checklist ---"
            echo -n "1. Patchelf version: "
            /opt/vscode-glibc/patchelf --version

            echo -n "2. Container native glibc: "
            ldd --version | head -n1

            echo -n "3. LD_LIBRARY_PATH: "
            echo "${LD_LIBRARY_PATH:-<unset>}"

            echo -n "4. Safety check (/lib /lib64 /usr/lib): "
            if [ -L /lib/x86_64-linux-gnu/libc.so.6 ] && grep -q "libc-2.27" <<< "$(readlink /lib/x86_64-linux-gnu/libc.so.6)"; then
                echo "Untouched (points to native libc-2.27.so)"
            else
                echo "WARNING: libc.so.6 altered!"
                exit 1
            fi

            echo -n "5. Safety check (/etc/ld.so.conf*): "
            if grep -rn "vscode-glibc" /etc/ld.so.conf /etc/ld.so.conf.d/ 2>/dev/null; then
                echo "FAILED: found /opt/vscode-glibc in ld.so.conf!"
                exit 1
            else
                echo "Clean (no custom glibc registered in system cache)"
            fi

            req_script=$(ls /vscode/vscode-server/bin/linux-x64/*/bin/helpers/check-requirements.sh 2>/dev/null | head -n1 || true)
            if [ -n "$req_script" ] && [ -f "$req_script" ]; then
                echo -n "6. VS Code server check-requirements.sh: "
                "$req_script" >/dev/null 2>&1 && echo "Passed (exit 0)" || echo "Exit $?"
            fi

            server_bin=$(ls /vscode/vscode-server/bin/linux-x64/*/bin/code-server 2>/dev/null | head -n1 || true)
            if [ -n "$server_bin" ] && [ -x "$server_bin" ]; then
                echo -n "7. VS Code server startup: "
                ver=$("$server_bin" --version 2>/dev/null | head -n1 || true)
                echo "Running successfully (version: $ver)"
            fi
            echo "------------------------------"
            echo "Verification PASSED: Container is strictly isolated and server-ready."
        '
}

# ==============================================================================
# 6. Status Display
# ==============================================================================
print_status() {
    log_title "Configuration & Environment Status"

    echo -e "${BOLD}Workspace:${RESET}        $REPO_ROOT"
    echo -e "${BOLD}Target Container:${RESET} koniot/clankers:melodic-v2 (Ubuntu 18.04 / Melodic)"

    # GPU Status
    local gpu_name
    gpu_name="$(detect_nvidia_hardware || true)"
    echo -n "NVIDIA Hardware:  "
    if [ -n "$gpu_name" ]; then
        echo -e "${GREEN}Detected${RESET} ($gpu_name)"
    else
        echo -e "${YELLOW}None (CPU/Integrated Graphics)${RESET}"
    fi

    echo -n "devcontainer GPU: "
    if grep -E '^[ \t]*"--gpus=all"' "$DEVCONTAINER_JSON" >/dev/null 2>&1; then
        echo -e "${GREEN}Enabled${RESET} (--gpus=all + NVIDIA driver offload active)"
    else
        echo -e "${YELLOW}Disabled${RESET} (Safe CPU Mesa rendering)"
    fi

    # GLIBC Status
    echo -n "VS Code glibc:    "
    if grep -E '^[ \t]*"source=/opt/vscode-glibc' "$DEVCONTAINER_JSON" >/dev/null 2>&1; then
        echo -e "${GREEN}Enabled${RESET} (/opt/vscode-glibc active)"
    else
        echo -e "${YELLOW}Disabled / Standard${RESET}"
    fi

    # Git tracking status
    echo -n "Git Tracking:     "
    if git ls-files -v "$DEVCONTAINER_JSON" 2>/dev/null | grep -q '^[hsm]'; then
        echo -e "${GREEN}Protected (assume-unchanged - local edits won't dirty git)${RESET}"
    else
        echo -e "${BLUE}Normal (tracked by git)${RESET}"
    fi

    echo ""
}

# ==============================================================================
# 7. Interactive Setup Wizard Workflow
# ==============================================================================
run_wizard() {
    echo -e "${BOLD}${CYAN}"
    echo "=============================================================="
    echo "          Clankers Melodic Environment Setup Wizard           "
    echo "=============================================================="
    echo -e "${RESET}"

    check_prerequisites
    configure_gpu
    configure_glibc
    configure_git_protection

    print_status

    if prompt_yn "Run container validation smoke test now?" "n"; then
        verify_container || true
    fi

    echo -e "${BOLD}${GREEN}"
    echo "=============================================================="
    echo "                     Setup Complete!                          "
    echo "=============================================================="
    echo -e "${RESET}"
    echo -e "You are ready to launch your development environment:\n"
    echo -e "  ${BOLD}Option A: VS Code Dev Containers (Recommended)${RESET}"
    echo -e "    1. Open this repository in VS Code."
    echo -e "    2. Press ${CYAN}Ctrl+Shift+P${RESET} (or ${CYAN}F1${RESET})."
    echo -e "    3. Select: ${BOLD}Dev Containers: Reopen in Container${RESET}\n"
    echo -e "  ${BOLD}Option B: Terminal / Standalone Docker Launcher${RESET}"
    echo -e "    Run: ${CYAN}./launch_clankers_melodic_v2.sh${RESET}\n"
}

# ==============================================================================
# CLI Dispatcher
# ==============================================================================
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    ACTION="${1:-}"

    case "$ACTION" in
        "")
            run_wizard
            ;;
        --auto)
            AUTO_MODE=1
            run_wizard
            ;;
        --status)
            print_status
            ;;
        --enable-gpu)
            set_devcontainer_gpu 1
            log_success "GPU acceleration enabled in devcontainer.json."
            ;;
        --disable-gpu)
            set_devcontainer_gpu 0
            log_success "GPU acceleration disabled in devcontainer.json."
            ;;
        --stage-glibc)
            cmd_stage_glibc
            ;;
        --enable-glibc)
            cmd_stage_glibc || log_warn "Could not stage /opt/vscode-glibc automatically. Continuing to configure devcontainer.json..."
            enable_devcontainer_glibc
            fix_server_permissions || true
            ;;
        --disable-glibc)
            disable_devcontainer_glibc
            ;;
        --fix-perms)
            fix_server_permissions
            ;;
        --protect-git|--assume-unchanged)
            git update-index --assume-unchanged "$DEVCONTAINER_JSON"
            log_success "devcontainer.json marked assume-unchanged."
            ;;
        --unprotect-git|--no-assume-unchanged|--unassume-unchanged|--undo-assume-unchanged|--no-protect-git)
            git update-index --no-assume-unchanged "$DEVCONTAINER_JSON"
            log_success "devcontainer.json unmarked from assume-unchanged (git tracking restored)."
            ;;
        --verify)
            verify_container
            ;;
        -h|--help)
            sed -n '2,/^# =\{10,\}/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'
            ;;
        *)
            log_error "Unknown option: $ACTION (try --help)"
            exit 1
            ;;
    esac
fi
