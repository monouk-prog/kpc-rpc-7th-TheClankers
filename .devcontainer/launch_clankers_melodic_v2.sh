#!/usr/bin/env bash
# ============================================================
# Clankers Docker launcher (Melodic v2)
#
# Usage: ./launch_clankers_melodic.sh [options]
#   -w, --workspace PATH   Host folder that holds catkin_ws (default: ~/kibo_melodic_ws)
#       --pull             Force re-pull of the image (fixes stale local image)
#       --no-clean         Keep build/ and devel/ (default: wipe and rebuild)
#       --no-gpu           Skip GPU passthrough
#   -h, --help             Show this help
#
# Env overrides: CLANKERS_IMAGE, CLANKERS_WORKSPACE
# ============================================================

set -uo pipefail

IMAGE="${CLANKERS_IMAGE:-koniot/clankers:melodic-v2}"
WORKSPACE="${CLANKERS_WORKSPACE:-$HOME/kibo_melodic_ws}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAR_FILE="$SCRIPT_DIR/koniot-clankers-melodic-v2.tar"
CONTAINER_NAME="clankers_melodic"
SSH_PORT=2223
# Layout on the host:      <WORKSPACE>/catkin_ws/src/...
# Inside the container:    ~/kibo_melodic_ws/catkin_ws  (and ~/catkin_ws links to it)
MOUNT_NAME="kibo_melodic_ws"
CATKIN_REL="catkin_ws"

FORCE_PULL=0
CLEAN_BUILD=1
NO_GPU=0

info() { echo "[clankers] $*"; }
warn() { echo "[clankers] WARNING: $*" >&2; }
die()  { echo "[clankers] ERROR: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        -w|--workspace) [ $# -ge 2 ] || die "--workspace needs a path"; WORKSPACE="$2"; shift ;;
        --pull)         FORCE_PULL=1 ;;
        --no-clean)     CLEAN_BUILD=0 ;;
        --no-gpu)       NO_GPU=1 ;;
        -h|--help)      sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)              die "Unknown option: $1 (try --help)" ;;
    esac
    shift
done

WORKSPACE="${WORKSPACE%/}"
case "$WORKSPACE" in
    /*) ;;
    *)  WORKSPACE="$(pwd)/$WORKSPACE" ;;
esac

# ------------------------------------------------------------
# Docker checks
# ------------------------------------------------------------
command -v docker &> /dev/null || die "Docker is not installed."
if ! docker info &> /dev/null; then
    die "Cannot talk to the Docker daemon. Is it running? Are you in the docker group?
       Try: sudo systemctl start docker && sudo usermod -aG docker \$USER  (then log out/in)"
fi

# ------------------------------------------------------------
# Already running? Just attach.
# ------------------------------------------------------------
if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    info "Container '$CONTAINER_NAME' is already running. Opening another shell in it."
    exec docker exec -it -u clankers -w /home/clankers/catkin_ws "$CONTAINER_NAME" bash -l
fi
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    info "Removing stale stopped container '$CONTAINER_NAME'."
    docker rm -f "$CONTAINER_NAME" &> /dev/null
fi

# ------------------------------------------------------------
# Architecture
# ------------------------------------------------------------
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)        PLATFORM="amd64" ;;
    aarch64|arm64) PLATFORM="arm64" ;;
    *)             die "Unsupported architecture: $ARCH" ;;
esac

# ------------------------------------------------------------
# Workspace setup (creates the catkin_ws the container links to)
# ------------------------------------------------------------
CATKIN_HOST="$WORKSPACE/$CATKIN_REL"

[ -d "$CATKIN_HOST/src" ] || info "Creating new catkin workspace: $CATKIN_HOST"
mkdir -p "$CATKIN_HOST/src" || die "Cannot create $CATKIN_HOST/src (permissions? try a different --workspace)"
[ -w "$CATKIN_HOST" ] || warn "$CATKIN_HOST is not writable by you; the build will likely fail."

# ------------------------------------------------------------
# Image: use local, pull, or load tar
# ------------------------------------------------------------
if [ "$FORCE_PULL" = 1 ]; then
    info "Pulling latest $IMAGE ..."
    docker pull "$IMAGE" || die "Failed to pull $IMAGE."
elif docker image inspect "$IMAGE" &> /dev/null; then
    info "Image found locally: $IMAGE   (use --pull if you suspect it is outdated)"
else
    echo
    echo "========================================"
    echo "      Clankers Docker Image Source"
    echo "========================================"
    echo "Selected image: $IMAGE"
    echo "Architecture:   $PLATFORM"
    echo "1) Pull image from Docker Hub"
    echo "2) Load offline .tar file ($TAR_FILE)"
    echo

    if [ -t 0 ]; then
        while true; do
            read -rp "Select image source [1/2]: " IMAGE_SOURCE
            case "$IMAGE_SOURCE" in
                1)
                    docker pull "$IMAGE" || die "Failed to pull $IMAGE from Docker Hub."
                    break ;;
                2)
                    if [ ! -f "$TAR_FILE" ]; then
                        warn "Offline image not found: $TAR_FILE"
                        continue
                    fi
                    info "Loading image from $TAR_FILE ..."
                    if command -v pv &> /dev/null; then
                        pv "$TAR_FILE" | docker load || die "docker load failed."
                    else
                        docker load -i "$TAR_FILE" || die "docker load failed."
                    fi
                    break ;;
                *)
                    echo "Kom pin pek >:( , Please enter 1 or 2." ;;
            esac
        done
    else
        info "Non-interactive shell: pulling from Docker Hub."
        docker pull "$IMAGE" || die "Failed to pull $IMAGE."
    fi

    docker image inspect "$IMAGE" &> /dev/null || \
        die "Image '$IMAGE' still not present after pull/load (the tar may be tagged differently). Check: docker images"
fi

IMG_ARCH=$(docker image inspect --format '{{.Architecture}}' "$IMAGE" 2>/dev/null || true)
if [ -n "$IMG_ARCH" ] && [ "$IMG_ARCH" != "$PLATFORM" ]; then
    warn "Image is $IMG_ARCH but host is $PLATFORM - it will run under emulation (slow) or fail."
fi

# Sanity check: does this image actually contain the expected user?
if ! docker run --rm --entrypoint id "$IMAGE" -u clankers &> /dev/null; then
    die "Image '$IMAGE' has no 'clankers' user - it is not the right/current image.
       Fix: re-run with --pull   (or load the latest tar)"
fi

# ------------------------------------------------------------
# X11 (native Linux)
# ------------------------------------------------------------
[ -z "${DISPLAY:-}" ] && export DISPLAY=:0

if ! command -v xhost &> /dev/null; then
    warn "xhost not found; trying to install x11-xserver-utils..."
    (sudo apt-get update && sudo apt-get install -y x11-xserver-utils) \
        || warn "Could not install xhost. GUI apps (Gazebo/RViz) may fail to open."
fi

if command -v xhost &> /dev/null; then
    if xhost +local: &> /dev/null; then
        info "X11 access granted. DISPLAY=$DISPLAY"
    else
        warn "xhost failed (no X server / Wayland without XWayland?). GUI apps may not work."
    fi
fi

cleanup() {
    command -v xhost &> /dev/null && xhost -local: &> /dev/null
}
trap cleanup EXIT

# ------------------------------------------------------------
# Docker run arguments
# ------------------------------------------------------------
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

DOCKER_ARGS=(
    --rm
    -it
    --name "$CONTAINER_NAME"
    --hostname "$CONTAINER_NAME"
    --ipc host
    --network host
    -e DISPLAY="$DISPLAY"
    -e XDG_RUNTIME_DIR=/tmp/runtime-clankers
    -e QT_X11_NO_MITSHM=1
    -e HOST_UID="$HOST_UID"
    -e HOST_GID="$HOST_GID"
    -e CLEAN_BUILD="$CLEAN_BUILD"
    -e CATKIN_REL="$CATKIN_REL"
    -e MOUNT_NAME="$MOUNT_NAME"
    -e SSH_PORT="$SSH_PORT"
    -v /tmp/.X11-unix:/tmp/.X11-unix:rw
    -v "$WORKSPACE:/home/clankers/$MOUNT_NAME"
)

# ---- GPU (only if the NVIDIA container runtime is actually installed) ----
if [ "$NO_GPU" = 0 ] && command -v nvidia-smi &> /dev/null; then
    if docker info 2>/dev/null | grep -qi nvidia; then
        GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -n1)
        info "NVIDIA GPU detected${GPU_NAME:+: $GPU_NAME}. Enabling passthrough."
        DOCKER_ARGS+=(
            --gpus all
            -e NVIDIA_VISIBLE_DEVICES=all
            -e NVIDIA_DRIVER_CAPABILITIES=all
            -e __NV_PRIME_RENDER_OFFLOAD=1
            -e __GLX_VENDOR_LIBRARY_NAME=nvidia
        )
    else
        warn "nvidia-smi found but Docker has no NVIDIA runtime (install nvidia-container-toolkit). Running without GPU."
    fi
fi

# ---- DRI + group access (numeric host GIDs: group names may not exist in the image) ----
if [ -d /dev/dri ]; then
    info "Direct Rendering Infrastructure (DRI) detected."
    DOCKER_ARGS+=(--device /dev/dri)
fi
for grp in video render; do
    gid=$(getent group "$grp" 2>/dev/null | cut -d: -f3)
    [ -n "$gid" ] && DOCKER_ARGS+=(--group-add "$gid")
done

# ------------------------------------------------------------
# In-container init script (runs as root, then drops to clankers)
# ------------------------------------------------------------
read -r -d '' INIT_SCRIPT <<'INIT_EOF'
set -u
CK_HOME=/home/clankers
WS="$CK_HOME/$MOUNT_NAME/$CATKIN_REL"

# --- 0. Map container hostname to localhost in /etc/hosts ---
HOST_NAME="$(hostname)"
grep -qw "$HOST_NAME" /etc/hosts || echo "127.0.0.1 $HOST_NAME" >> /etc/hosts

# --- 1. Match container user to host user so bind-mounted files are writable ---
if [ "${HOST_UID:-0}" != "0" ] && [ "$(id -u clankers)" != "$HOST_UID" ]; then
    PGRP=$(id -gn clankers)
    groupmod -o -g "$HOST_GID" "$PGRP" 2>/dev/null || echo "[init] WARNING: groupmod failed"
    usermod  -o -u "$HOST_UID" -g "$HOST_GID" clankers 2>/dev/null || echo "[init] WARNING: usermod failed"
fi
[ "${HOST_UID:-0}" = "0" ] && echo "[init] WARNING: running as host root; files in the workspace will be root-owned."

# --- 2. Runtime dir ---
mkdir -p /tmp/runtime-clankers
chown clankers: /tmp/runtime-clankers
chmod 700 /tmp/runtime-clankers

# --- 3. SSH (loopback only; host network shares the host's ports) ---
if [ -x /usr/sbin/sshd ]; then
    mkdir -p /run/sshd
    /usr/sbin/sshd -p "$SSH_PORT" -o ListenAddress=127.0.0.1 -E /tmp/sshd.log \
        || echo "[init] WARNING: sshd failed to start (port $SSH_PORT busy?) - see /tmp/sshd.log"
else
    echo "[init] NOTE: openssh-server not in this image; SSH disabled."
fi

# --- 4. catkin_ws link (never leave a dangling link) ---
mkdir -p "$WS/src"
rm -rf "$CK_HOME/catkin_ws"
ln -s "$WS" "$CK_HOME/catkin_ws"
chown -h clankers: "$CK_HOME/catkin_ws"
if ! su clankers -c "test -w '$WS'"; then
    echo "[init] WARNING: clankers cannot write to $WS - build will fail (check host folder permissions)."
fi

# --- 5. Environment for login shells ---
{
    echo "export DISPLAY='${DISPLAY:-:0}'"
    echo "export QT_X11_NO_MITSHM=1"
    echo "export XDG_RUNTIME_DIR=/tmp/runtime-clankers"
    [ -n "${__NV_PRIME_RENDER_OFFLOAD:-}" ] && echo "export __NV_PRIME_RENDER_OFFLOAD='$__NV_PRIME_RENDER_OFFLOAD'"
    [ -n "${__GLX_VENDOR_LIBRARY_NAME:-}" ]  && echo "export __GLX_VENDOR_LIBRARY_NAME='$__GLX_VENDOR_LIBRARY_NAME'"
} > /etc/profile.d/clankers_env.sh

# Underlay workspace. The Python 3 overlay chains the simulator workspace and ROS itself,
# so sourcing it once gives everything. Fall back to the plain simulator workspace.
UNDERLAY_SETUP=""
for p in /opt/ros_python3_ws/devel/setup.bash \
         /opt/intball2_ws/Int-Ball2_platform_simulator/devel/setup.bash; do
    [ -f "$p" ] && UNDERLAY_SETUP="$p" && break
done
[ -z "$UNDERLAY_SETUP" ] && echo "[init] WARNING: no Int-Ball2 / Python 3 overlay setup file found in image."

# Single idempotent rc file instead of appending to .bashrc repeatedly
cat > "$CK_HOME/.clankers_rc" <<RC_EOF
source /opt/ros/melodic/setup.bash
[ -f "$UNDERLAY_SETUP" ] && source "$UNDERLAY_SETUP"
[ -f "\$HOME/catkin_ws/devel/setup.bash" ] && source "\$HOME/catkin_ws/devel/setup.bash"
export TURTLEBOT3_MODEL=burger
cd ~/catkin_ws 2>/dev/null || true
RC_EOF
grep -q clankers_rc "$CK_HOME/.bashrc" 2>/dev/null || \
    echo '[ -f ~/.clankers_rc ] && . ~/.clankers_rc' >> "$CK_HOME/.bashrc"
# make sure login shells (su -) actually read .bashrc
[ -f "$CK_HOME/.bash_profile" ] || echo '[ -f ~/.bashrc ] && . ~/.bashrc' > "$CK_HOME/.bash_profile"
chown clankers: "$CK_HOME/.clankers_rc" "$CK_HOME/.bashrc" "$CK_HOME/.bash_profile"

# --- 6. Build script (runs as clankers) ---
cat > /tmp/build_ws.sh <<'BUILD_EOF'
cd ~/catkin_ws || { echo "[build] cannot cd to ~/catkin_ws"; exit 1; }
if [ "$1" = "1" ]; then
    echo "[build] Cleaning build/ and devel/ ..."
    rm -rf build devel
fi
source ~/.clankers_rc
if [ -z "$(find src -maxdepth 3 -name package.xml 2>/dev/null | head -n1)" ]; then
    echo "[build] NOTE: no ROS packages found in $(pwd)/src (empty workspace)."
fi
echo "[build] Running catkin_make ..."
if catkin_make; then
    echo
    echo "==================================================="
    echo " (ദ്ദി ˙ᗜ˙) Done! Build succeeded."
    echo "==================================================="
else
    echo
    echo "==================================================="
    echo " BUILD FAILED - scroll up for the error."
    echo " You still get a shell; fix and re-run catkin_make."
    echo "==================================================="
fi
BUILD_EOF
chmod 755 /tmp/build_ws.sh

su - clankers -c "bash /tmp/build_ws.sh '$CLEAN_BUILD'"

exec su - clankers
INIT_EOF

# ------------------------------------------------------------
# Start container
# ------------------------------------------------------------
echo
echo "========================================"
echo " Starting Clankers Docker container"
echo "========================================"
echo "Image:        $IMAGE"
echo "Architecture: $PLATFORM"
echo "Workspace:    $WORKSPACE"
echo "catkin_ws:    $CATKIN_HOST"
echo "Host UID/GID: $HOST_UID/$HOST_GID"
echo "SSH access:   ssh clankers@localhost -p $SSH_PORT (password: 123, localhost only)"
echo

docker run "${DOCKER_ARGS[@]}" --entrypoint bash "$IMAGE" -c "$INIT_SCRIPT"