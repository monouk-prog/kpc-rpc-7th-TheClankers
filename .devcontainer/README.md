## 2. Quickstart & Automated Setup

To configure your local development environment for your specific machine (hardware GPU detection, VS Code glibc compatibility, and git protection), run the unified interactive setup wizard:

```bash
./.devcontainer/setup.sh
```

Or run non-interactively with auto-detection:
```bash
./.devcontainer/setup.sh --auto
```

### What the Setup Wizard Does:
1. **Verifies Prerequisites:** Confirms Linux x86_64, Docker daemon access for your user, X11 display forwarding (`xhost +local:`), and pre-creates `src/` and `/tmp/runtime-clankers`.
2. **GPU Detection & Configuration:** Detects whether your machine has an NVIDIA GPU and whether `nvidia-container-toolkit` is configured in Docker. If supported, it enables GPU acceleration in `devcontainer.json`; if not (e.g. Intel/AMD/non-toolkit), it configures safe CPU Mesa software rendering so the container never crashes on startup.
3. **VS Code Server GLIBC (>= 2.28) Compatibility:** Checks your host glibc version. For hosts on glibc >= 2.28 (e.g. Ubuntu 20.04/22.04/24.04), it stages isolated compatibility files in `/opt/vscode-glibc` without touching container system libraries.
4. **Git Protection:** Prompts to mark `.devcontainer/devcontainer.json` as `assume-unchanged` so local hardware differences are never committed to git or cause merge conflicts for teammates.

```bash
./.devcontainer/setup.sh --status              # View current hardware, GPU, glibc, and git tracking status
./.devcontainer/setup.sh --enable-gpu          # Force enable GPU passthrough
./.devcontainer/setup.sh --disable-gpu         # Force disable GPU (safe CPU Mesa rendering)
./.devcontainer/setup.sh --enable-glibc        # Stage and enable VS Code Server glibc compatibility
./.devcontainer/setup.sh --disable-glibc       # Disable VS Code Server glibc compatibility
./.devcontainer/setup.sh --fix-perms           # Fix ownership on /vscode volume & ~/.vscode-server for UID 1000
./.devcontainer/setup.sh --protect-git         # Ignore local devcontainer.json changes in git (--assume-unchanged)
./.devcontainer/setup.sh --no-assume-unchanged # Re-enable git tracking on devcontainer.json (--unprotect-git)
```

---

## 3. Launching Your Environment

### Option A: VS Code Dev Containers (Recommended)

1. Open this repository in VS Code or Antigravity on your host.
2. Install the **Dev Containers** extension (`ms-vscode-remote.remote-containers`).
3. Press `F1` (or `Ctrl+Shift+P`) and choose:
   ```
   Dev Containers: Reopen in Container
   ```
4. The container builds from [.devcontainer/Dockerfile](Dockerfile) and automatically initializes the ROS workspace.

### Option B: Standalone Launcher Script

To run the container outside VS Code with GPU and X11 display forwarding:
```bash
./.devcontainer/launch_clankers_melodic_v2.sh
```

---

## 4. Opt-In VS Code Server `GLIBC >= 2.28` Compatibility Setup

### Problem Description
Recent releases of VS Code Server (powered by Node.js 20/24) require `glibc >= 2.28`. When starting inside an Ubuntu 18.04 container (`glibc 2.27`), the remote server fails during startup with:
```
Warning: Missing GLIBC >= 2.28! from /lib/x86_64-linux-gnu/libc.so.6
Error: Missing required dependencies.
Exit code 99
```

### Strict Safety & Isolation Rules
Because ROS Melodic requires Ubuntu 18.04, system packages and project builds must remain on native `glibc 2.27`.
1. **Never overwrite or symlink** container system libraries in `/lib`, `/lib64`, or `/usr/lib`.
2. **Never add** the custom `glibc` directory to `LD_LIBRARY_PATH` or `/etc/ld.so.conf*`.
3. **Keep all compatibility artifacts strictly isolated** in `/opt/vscode-glibc`.
4. **Opt-in only:** The default image and repository configuration do **not** bake `/opt/vscode-glibc` into the base image unconditionally, preventing host dependency drift for other teammates.

---

### Automated Setup via `./.devcontainer/setup.sh`

The unified helper script [.devcontainer/setup.sh](setup.sh) manages staging, devcontainer configuration, and permissions:

#### 1. Stage Compatibility Files on Host
```bash
./.devcontainer/setup.sh --stage-glibc
```
- Verifies that the host system has `glibc >= 2.28` (e.g., Ubuntu 22.04 has `glibc 2.35`).
- Downloads and installs a statically-linked `patchelf` (version `0.18.0` or newer) at `/opt/vscode-glibc/patchelf.bin`, and installs an ownership-fixing wrapper at `/opt/vscode-glibc/patchelf` that ensures target binaries in `/vscode` are writable before invoking `patchelf.bin`.
- Copies required dynamic linker and shared libraries (`ld-linux-x86-64.so.2`, `libc.so.6`, `libm.so.6`, `libdl.so.2`, `libpthread.so.0`, `librt.so.1`, `libresolv.so.2`, `libstdc++.so.6`, `libgcc_s.so.1`) from the host into `/opt/vscode-glibc/lib` using `cp -L` (dereferencing symlinks so files are fully self-contained).
- Sets `0755` permissions across `/opt/vscode-glibc`.

#### 2. Enable in Dev Container
```bash
./.devcontainer/setup.sh --enable-glibc
```
- Adds the `/opt/vscode-glibc` bind-mount to [.devcontainer/devcontainer.json](devcontainer.json):
  ```json
  "source=/opt/vscode-glibc,target=/opt/vscode-glibc,type=bind,consistency=cached"
  ```
- Configures container environment overrides:
  ```json
  "VSCODE_SERVER_CUSTOM_GLIBC_LINKER": "/opt/vscode-glibc/lib/ld-linux-x86-64.so.2",
  "VSCODE_SERVER_CUSTOM_GLIBC_PATH": "/opt/vscode-glibc/lib",
  "VSCODE_SERVER_PATCHELF_PATH": "/opt/vscode-glibc/patchelf"
  ```
- Ensures Docker volume `vscode` and server directories (`~/.vscode-server`) are owned by `clankers` (`uid=1000`), preventing `patchelf: Permission denied` errors when patching `node`. If permissions ever get out of sync, you can run `./.devcontainer/setup.sh --fix-perms` as a manual fallback.

#### 3. Verify Container Isolation & Server Startup
```bash
./.devcontainer/setup.sh --verify
```
Runs an in-container check verifying:
- `/opt/vscode-glibc/patchelf --version` reports `>= 0.18`.
- Container `ldd --version` reports native `2.27`.
- System `/lib/x86_64-linux-gnu/libc.so.6` points to native `libc-2.27.so`.
- `LD_LIBRARY_PATH` is clean.
- `check-requirements.sh` exits `0` and `code-server` executes successfully.

#### 4. Disabling / Restoring Standard Configuration
If you want to disable the opt-in overrides and restore standard `devcontainer.json`:
```bash
./.devcontainer/setup.sh --disable-glibc
```

---

## 5. Fallback Option (Host Editing + Container Execution)

If running the in-container VS Code Server is not desired or encounters extension/binary incompatibilities:
1. **Edit on the Host:** Open and edit project files directly on the Ubuntu 22.04 host using your preferred editor.
2. **Build and Run in Container Shell:**
   - Launch the container:
     ```bash
     ./.devcontainer/launch_clankers_melodic_v2.sh
     ```
   - Or execute commands into a running container:
     ```bash
     docker exec -it -u clankers clankers_melodic bash -l
     ```
   - Inside the container, standard ROS tools (`catkin_make`, `roslaunch`, `rostopic`) operate directly on your mounted workspace with native `glibc 2.27`.
