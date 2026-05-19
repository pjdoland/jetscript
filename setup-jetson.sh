#!/usr/bin/env bash
#
# setup-jetson.sh
#
# One-shot setup for Jetson Orin Nano Super on JetPack 6.2 (Ubuntu 22.04
# ARM64, GNOME) to run headless with:
#   * x11vnc tuned for macOS Screen Sharing.app (Mac's built-in client)
#   * GDM3 autologin (so an X session exists at :0 for VNC to attach to;
#     without autologin, x11vnc accepts connections and immediately drops
#     them because it can't read GDM's Xauthority)
#   * Chromium via snap (with the snapd 2.70 regression worked around)
#   * Node.js 20 LTS + Claude Code
#
# Resolution: by default this script does NOT force a resolution. The
# DisplayPort dummy plug's EDID drives it. Cheap dummy plugs often report
# only 1024x768; a better one (4K-capable headless emulator) advertises
# proper modes. Set FORCE_RESOLUTION=1 to enable the xorg snippet, but
# note that it broke X startup on at least one test box.
#
# Run this ON the Jetson (e.g. over SSH inside tmux) as your regular user.
# It sudos where needed. Re-running is safe; every step is idempotent.
#
# After it finishes, reboot. Then from your Mac:
#   ssh -L 5900:localhost:5900 youruser@jetson.local
# Finder > Go > Connect to Server > vnc://localhost  (VNC layer is plain,
# tunnel it through SSH on anything other than a trusted LAN.)

set -Eeuo pipefail

### -------- config (override via env if you like) --------

VNC_PASSWORD_PROMPT="${VNC_PASSWORD_PROMPT:-1}"
# FORCE_RESOLUTION defaults OFF. The xorg snippet that locks 1920x1080 on
# the nvidia driver was too aggressive on cheap DisplayPort dummy plugs in
# testing (broke X startup, or got overridden anyway by the plug's EDID).
# Set to 1 only if you have a known-good EDID source.
FORCE_RESOLUTION="${FORCE_RESOLUTION:-0}"
# VNC_RESOLUTION: target resolution to enforce at X session start via xrandr.
# Works with any dummy plug that advertises at least the required pixel
# clock (even if its EDID lists only smaller native modes). Set empty to
# disable. Examples: "1920x1080" "2560x1440" "3840x2160".
VNC_RESOLUTION="${VNC_RESOLUTION:-1920x1080}"
VNC_REFRESH="${VNC_REFRESH:-60}"
INSTALL_CHROMIUM="${INSTALL_CHROMIUM:-1}"
INSTALL_CLAUDE_CODE="${INSTALL_CLAUDE_CODE:-1}"
ENABLE_AUTOLOGIN="${ENABLE_AUTOLOGIN:-1}"
SKIP_APT_UPDATE="${SKIP_APT_UPDATE:-0}"
# DO_FULL_UPGRADE: run 'apt-get full-upgrade' before installing anything.
# Fresh Jetson images ship with hundreds of pending security updates, so
# this is on by default. It can take 10-30 minutes on the first run. Set
# to 0 to skip.
DO_FULL_UPGRADE="${DO_FULL_UPGRADE:-1}"

### -------- logging + error trap --------

LOGFILE="/tmp/setup-jetson-$(date +%Y%m%d-%H%M%S).log"
# Mirror everything to logfile.
exec > >(tee -a "$LOGFILE") 2>&1

log()  { printf "\n\033[1;36m==>\033[0m %s\n" "$*"; }
ok()   { printf "    \033[1;32mok\033[0m %s\n" "$*"; }
warn() { printf "\n\033[1;33m!! \033[0m %s\n" "$*" >&2; }
die()  { printf "\n\033[1;31mxx \033[0m %s\n" "$*" >&2; exit 1; }

on_error() {
    local exit_code=$?
    local line=$1
    local cmd=$2
    printf "\n\033[1;31mxx FAILED\033[0m at line %s (exit %s)\n" "$line" "$exit_code" >&2
    printf "    last command: %s\n" "$cmd" >&2
    printf "    full log: %s\n" "$LOGFILE" >&2
    printf "    re-running this script is safe; it will pick up where it left off.\n" >&2
    exit "$exit_code"
}
trap 'on_error $LINENO "$BASH_COMMAND"' ERR

log "Logging to $LOGFILE"

### -------- preflight --------

[[ $EUID -ne 0 ]] || die "Run as your regular user, not root. The script sudos as needed."
command -v sudo >/dev/null || die "sudo is required."

# We use interactive prompts (sudo, x11vnc -storepasswd). Need a TTY.
if [[ ! -t 0 ]]; then
    warn "No TTY on stdin. If sudo or the VNC password prompt block, re-run with: ssh -t"
fi

# Platform sanity.
[[ "$(uname -s)" == "Linux" ]] || die "This script only runs on Linux."
ARCH="$(uname -m)"
[[ "$ARCH" == "aarch64" ]] || warn "Arch is $ARCH; this script is intended for arm64 Jetson."

if [[ -r /etc/nv_tegra_release ]]; then
    ok "Detected Tegra: $(head -n1 /etc/nv_tegra_release)"
else
    warn "No /etc/nv_tegra_release; this looks like a non-Jetson box. Continuing anyway."
fi

if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    ok "OS: ${PRETTY_NAME:-unknown}"
    case "${VERSION_ID:-}" in
        22.04) ;;
        *) warn "Expected Ubuntu 22.04; got ${VERSION_ID:-unknown}. Proceeding." ;;
    esac
fi

# Network reachability (snap, NodeSource, apt all need it).
if ! curl -fsS --max-time 8 https://deb.nodesource.com >/dev/null 2>&1; then
    warn "Could not reach https://deb.nodesource.com . If you've configured a proxy, make sure sudo inherits it."
fi

# Resolve username/home without 'eval echo ~user'.
USER_NAME="$(id -un)"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
[[ -d "$USER_HOME" ]] || die "Could not determine home directory for $USER_NAME."
ok "User: $USER_NAME   Home: $USER_HOME"

# Disk space sanity: snap chromium is ~300 MB; node + npm cache more.
FREE_KB="$(df -P / | awk 'NR==2 {print $4}')"
if (( FREE_KB < 2 * 1024 * 1024 )); then
    warn "Less than 2 GB free on /. Snap chromium + node install may fail."
fi

# Wait for any existing apt lock (cloud-init / unattended-upgrades / dpkg).
wait_apt() {
    local locks=(/var/lib/dpkg/lock-frontend /var/lib/apt/lists/lock /var/cache/apt/archives/lock /var/lib/dpkg/lock)
    local i=0
    while sudo fuser "${locks[@]}" >/dev/null 2>&1; do
        if (( i == 0 )); then
            log "Waiting for another apt/dpkg process to finish..."
        fi
        ((i++)) || true
        if (( i > 120 )); then
            die "apt/dpkg lock held for over 10 minutes. Check: ps aux | grep -E 'apt|dpkg|unattended'"
        fi
        sleep 5
    done
}

# Prime sudo so subsequent calls don't block on password mid-script.
log "Priming sudo (you may be asked for your password once)"
sudo -v

# Keep sudo alive in the background for the duration of the script.
( while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done ) 2>/dev/null &
SUDO_KEEPALIVE_PID=$!
trap 'kill $SUDO_KEEPALIVE_PID 2>/dev/null || true' EXIT

### -------- 1. base packages --------

log "Installing base packages"
wait_apt
if [[ "$SKIP_APT_UPDATE" != "1" ]]; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
fi

if [[ "$DO_FULL_UPGRADE" == "1" ]]; then
    log "Running full system upgrade (this can take a while on a fresh image)"
    PENDING="$(apt list --upgradable 2>/dev/null | grep -c upgradable || true)"
    ok "${PENDING} packages upgradable"
    wait_apt
    # -o Dpkg::Options keeps existing config files on conflict (no interactive
    # prompt). NEEDRESTART_MODE=a auto-restarts daemons that need it (the
    # needrestart prompt is the usual reason 'apt upgrade' blocks).
    sudo \
        DEBIAN_FRONTEND=noninteractive \
        NEEDRESTART_MODE=a \
        NEEDRESTART_SUSPEND=1 \
        apt-get -y \
            -o Dpkg::Options::="--force-confdef" \
            -o Dpkg::Options::="--force-confold" \
            full-upgrade
    wait_apt
    sudo DEBIAN_FRONTEND=noninteractive apt-get -y autoremove --purge
    ok "system upgrade done"
fi

wait_apt
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    x11vnc \
    curl \
    ca-certificates \
    gnupg \
    net-tools \
    openssh-server \
    python3 \
    x11-xserver-utils
ok "base packages installed"

# Make sure sshd is enabled (we're already connected, but defensive).
sudo systemctl enable --now ssh >/dev/null 2>&1 || sudo systemctl enable --now sshd >/dev/null 2>&1 || true

### -------- 2. force 1920x1080 via Xorg --------

XORG_SNIPPET=/etc/X11/xorg.conf.d/10-jetson-headless.conf
if [[ "$FORCE_RESOLUTION" == "1" ]]; then
    log "Writing $XORG_SNIPPET to lock 1920x1080"
    sudo mkdir -p /etc/X11/xorg.conf.d
    # Use the nvidia driver, not the old "dummy" driver. Modern Orin/Tegra
    # X stack expects nvidia. AllowEmptyInitialConfiguration lets X come up
    # if no display is detected at boot. AllowNonEdidModes lets the modeline
    # win over whatever EDID the dummy plug presents.
    NEW_CONTENT="$(cat <<'EOF'
Section "ServerLayout"
    Identifier "Layout0"
    Screen 0 "Screen0"
EndSection

Section "Monitor"
    Identifier "Monitor0"
    HorizSync 28.0-80.0
    VertRefresh 48.0-75.0
    # 1920x1080 @ 60Hz CVT-RB
    Modeline "1920x1080" 138.50 1920 1968 2000 2080 1080 1083 1088 1111 +hsync -vsync
    Option "DPMS" "false"
EndSection

Section "Device"
    Identifier "Device0"
    Driver "nvidia"
    Option "AllowEmptyInitialConfiguration" "true"
    Option "ConnectedMonitor" "DFP-0"
    Option "ModeValidation" "DFP-0: AllowNonEdidModes, NoEdidMaxPClkCheck, NoVertRefreshCheck, NoHorizSyncCheck, NoMaxPClkCheck"
EndSection

Section "Screen"
    Identifier "Screen0"
    Device "Device0"
    Monitor "Monitor0"
    DefaultDepth 24
    SubSection "Display"
        Depth 24
        Modes "1920x1080"
        Virtual 1920 1080
    EndSubSection
EndSection
EOF
)"
    if [[ -f "$XORG_SNIPPET" ]] && diff -q <(printf '%s\n' "$NEW_CONTENT") "$XORG_SNIPPET" >/dev/null 2>&1; then
        ok "Xorg snippet already up to date"
    else
        [[ -f "$XORG_SNIPPET" ]] && sudo cp "$XORG_SNIPPET" "${XORG_SNIPPET}.bak.$(date +%s)"
        printf '%s\n' "$NEW_CONTENT" | sudo tee "$XORG_SNIPPET" >/dev/null
        ok "Xorg snippet written"
    fi
fi

### -------- 3. GDM3 autologin + force Xorg --------

if [[ "$ENABLE_AUTOLOGIN" == "1" ]]; then
    if ! systemctl list-unit-files | grep -q '^gdm'; then
        warn "GDM3 not detected. Skipping autologin. (Are you on lightdm/sddm?)"
    elif [[ -f /etc/gdm3/custom.conf ]]; then
        log "Configuring GDM3 autologin for $USER_NAME and forcing Xorg"
        GDM_CONF=/etc/gdm3/custom.conf
        sudo cp -n "$GDM_CONF" "${GDM_CONF}.bak.$(date +%s)" || true

        # Step 1: uncomment the stock commented-out lines if present. The
        # Ubuntu 22.04 default file has these as:
        #   #WaylandEnable=false
        #   #  AutomaticLoginEnable = true
        #   #  AutomaticLogin = user1
        # We handle the various leading-whitespace / spaces-around-equals
        # variations.
        sudo sed -i \
            -e 's/^#\s*WaylandEnable\s*=.*/WaylandEnable=false/' \
            -e 's/^#\s*AutomaticLoginEnable\s*=.*/AutomaticLoginEnable=true/' \
            -e "s/^#\s*AutomaticLogin\s*=.*/AutomaticLogin=${USER_NAME}/" \
            "$GDM_CONF"

        # Step 2: if any key is still missing (file has been customized,
        # or the comment style differs), inject under [daemon].
        for kv in "WaylandEnable=false" "AutomaticLoginEnable=true" "AutomaticLogin=${USER_NAME}"; do
            key="${kv%%=*}"
            if ! sudo grep -qE "^${key}\s*=" "$GDM_CONF"; then
                if sudo grep -qE '^\[daemon\]' "$GDM_CONF"; then
                    sudo sed -i "/^\[daemon\]/a ${kv}" "$GDM_CONF"
                else
                    printf '[daemon]\n%s\n' "$kv" | sudo tee -a "$GDM_CONF" >/dev/null
                fi
            fi
        done

        # Show the resulting effective config.
        echo "--- effective autologin/wayland lines ---"
        sudo grep -E '^(AutomaticLogin|WaylandEnable)' "$GDM_CONF" || true
        ok "GDM3 configured"
    else
        warn "/etc/gdm3/custom.conf not found; skipping autologin."
    fi
fi

### -------- 4. x11vnc password + systemd service --------

log "Setting up x11vnc"

# x11vnc runs as $USER_NAME but writes its log via -o /var/log/x11vnc.log;
# /var/log isn't user-writable by default, so pre-create the file with
# correct ownership. (Without this, x11vnc spams "Permission denied" and
# the -loop child respawns endlessly.)
sudo touch /var/log/x11vnc.log
sudo chown "$USER_NAME:$USER_NAME" /var/log/x11vnc.log
sudo chmod 644 /var/log/x11vnc.log

mkdir -p "$USER_HOME/.vnc"
chmod 700 "$USER_HOME/.vnc"

if [[ -s "$USER_HOME/.vnc/passwd" ]]; then
    ok "VNC password file already exists at $USER_HOME/.vnc/passwd (keeping it)"
elif [[ "$VNC_PASSWORD_PROMPT" == "1" ]]; then
    if [[ -t 0 ]]; then
        log "Set a VNC password (you'll type this into macOS Screen Sharing)"
        # Loop until x11vnc accepts the input (it requires non-empty + confirmation).
        until x11vnc -storepasswd "$USER_HOME/.vnc/passwd"; do
            warn "Password not set; try again."
        done
    else
        die "No TTY available for VNC password prompt. Re-run with 'ssh -t' or set VNC_PASSWORD_PROMPT=0 and create $USER_HOME/.vnc/passwd yourself with: x11vnc -storepasswd FILE"
    fi
fi

[[ -s "$USER_HOME/.vnc/passwd" ]] || die "VNC password file is empty; aborting before service install."
chmod 600 "$USER_HOME/.vnc/passwd"
chown -R "$USER_NAME:$USER_NAME" "$USER_HOME/.vnc"
ok "VNC password file present"

UNIT_PATH=/etc/systemd/system/x11vnc.service
# Key flags:
#   -display WAIT:0     wait for X :0 to come up, then attach
#   -auth guess         find the right Xauthority for the logged-in user.
#                       NOTE: x11vnc must run as the same user that owns the
#                       X session, otherwise it can't read /run/user/UID/
#                       gdm/Xauthority. That's why GDM autologin is required;
#                       without it, x11vnc accepts TCP connections and then
#                       drops them right after the RFB handshake.
#   -rfbauth ...passwd  password file (NOT -passwd; the latter breaks Apple client)
#   -rfbversion 3.3     Apple Screen Sharing.app speaks RFB 3.3 cleanly
#   -shared             allow simultaneous connections (Apple opens several)
#   -forever -loop      keep running across client disconnects and X restarts
#   -threads            parallel encoding; real win on multi-core Orin
#   -repeat             pass through repeated keystrokes for typing
#
# Intentionally NOT used:
#   -noxdamage   slows things down a lot; XDamage on Orin's nvidia is fine.
#   -ncache N    breaks rendering in macOS Screen Sharing.app (allocates an
#                off-screen framebuffer Apple's client doesn't know to crop,
#                so your desktop appears as a thin strip at the top).
NEW_UNIT="$(cat <<EOF
[Unit]
Description=x11vnc server (Mac Screen Sharing friendly)
After=graphical.target network-online.target
Wants=graphical.target network-online.target

[Service]
Type=simple
User=${USER_NAME}
Environment=DISPLAY=:0
ExecStart=/usr/bin/x11vnc -display WAIT:0 -auth guess -rfbauth ${USER_HOME}/.vnc/passwd -rfbversion 3.3 -shared -forever -loop -threads -repeat -o /var/log/x11vnc.log
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical.target
EOF
)"

if [[ -f "$UNIT_PATH" ]] && diff -q <(printf '%s\n' "$NEW_UNIT") "$UNIT_PATH" >/dev/null 2>&1; then
    ok "x11vnc.service already up to date"
else
    printf '%s\n' "$NEW_UNIT" | sudo tee "$UNIT_PATH" >/dev/null
    sudo systemctl daemon-reload
    ok "x11vnc.service installed"
fi
sudo systemctl enable x11vnc.service >/dev/null
ok "x11vnc.service enabled (will start at graphical.target after reboot)"

### -------- 4b. xrandr autostart to force VNC resolution --------

if [[ -n "$VNC_RESOLUTION" ]]; then
    log "Setting up xrandr autostart for ${VNC_RESOLUTION}@${VNC_REFRESH}Hz"

    mkdir -p "$USER_HOME/.local/bin"
    mkdir -p "$USER_HOME/.config/autostart"

    HELPER="$USER_HOME/.local/bin/force-vnc-resolution.sh"
    cat > "$HELPER" <<'HELPER_EOF'
#!/usr/bin/env bash
# Force the X session to a chosen resolution at login. Works around dummy
# plugs whose EDID advertises only low-res modes but whose pixel clock
# can handle more. Runs once at session start via ~/.config/autostart.
set -u

DESIRED="${1:-__DESIRED__}"
REFRESH="${2:-__REFRESH__}"

# Wait briefly for X / outputs to come up.
for _ in 1 2 3 4 5 6 7 8 9 10; do
    if command -v xrandr >/dev/null && xrandr --listmonitors >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
command -v xrandr >/dev/null || exit 0

OUTPUT=$(xrandr | awk '/ connected/ {print $1; exit}')
[ -z "$OUTPUT" ] && exit 0

LOG="$HOME/.local/share/force-vnc-resolution.log"
mkdir -p "$(dirname "$LOG")"
{
    echo "=== $(date) ==="
    echo "output: $OUTPUT  target: ${DESIRED}@${REFRESH}"
    echo "--- modes before ---"
    xrandr --query

    # If the desired mode already exists for this output, just switch.
    if xrandr --query | awk -v o="$OUTPUT" '
        $1==o && / connected/ {found=1; next}
        found && /^[A-Z]/ {found=0}
        found {print}
    ' | grep -qE "^\s*${DESIRED}\b"; then
        xrandr --output "$OUTPUT" --mode "$DESIRED" 2>&1
        echo "switched to existing mode $DESIRED"
    else
        # Generate a reduced-blanking modeline and add it.
        W="${DESIRED%x*}"
        H="${DESIRED#*x}"
        ML=$(cvt -r "$W" "$H" "$REFRESH" | awk '/Modeline/ {$1=""; sub(/^ /,""); print}')
        # ML is like:  "1920x1080R"  138.50  1920 1968 2000 2080 ...
        MNAME=$(printf '%s' "$ML" | awk '{print $1}' | tr -d '"')
        # Add the mode (ignore "BadName" if it's already added).
        eval "xrandr --newmode $ML" 2>&1 || true
        xrandr --addmode "$OUTPUT" "$MNAME" 2>&1 || true
        xrandr --output "$OUTPUT" --mode "$MNAME" 2>&1
        echo "added & switched to $MNAME"
    fi

    echo "--- modes after ---"
    xrandr --query
} >>"$LOG" 2>&1
HELPER_EOF

    sed -i \
        -e "s|__DESIRED__|${VNC_RESOLUTION}|g" \
        -e "s|__REFRESH__|${VNC_REFRESH}|g" \
        "$HELPER"
    chmod +x "$HELPER"

    AUTOSTART="$USER_HOME/.config/autostart/force-vnc-resolution.desktop"
    cat > "$AUTOSTART" <<EOF
[Desktop Entry]
Type=Application
Name=Force VNC Resolution
Comment=Apply xrandr at GNOME session start to set ${VNC_RESOLUTION}
Exec=${HELPER}
X-GNOME-Autostart-enabled=true
NoDisplay=true
Terminal=false
EOF
    ok "xrandr autostart installed (will fire at next login). Log: ~/.local/share/force-vnc-resolution.log"
fi

### -------- 5. Chromium: work around snapd 2.70 regression --------

if [[ "$INSTALL_CHROMIUM" == "1" ]]; then
    if ! command -v snap >/dev/null; then
        warn "snap not installed; installing snapd via apt"
        wait_apt
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y snapd
    fi

    SNAPD_VER="$(snap --version 2>/dev/null | awk '/^snapd/ {print $2}' || true)"
    log "Current snapd: ${SNAPD_VER:-unknown}"

    needs_downgrade=0
    if [[ -n "$SNAPD_VER" ]] && dpkg --compare-versions "$SNAPD_VER" ge "2.70"; then
        needs_downgrade=1
    fi

    if [[ "$needs_downgrade" == "1" ]]; then
        log "snapd >= 2.70 detected; downgrading and pinning (known Jetson kernel regression)"
        TMPDIR_SNAP="$(mktemp -d)"
        pushd "$TMPDIR_SNAP" >/dev/null
        # Revision 24724 is the last widely-confirmed-good snapd snap for
        # Jetson kernels. If this fails, you'll need to find a current
        # known-good revision; see the medium.com guide referenced in the
        # README comments at the top of this script.
        if sudo snap download snapd --revision=24724; then
            sudo snap ack ./snapd_24724.assert
            sudo snap install ./snapd_24724.snap
            ok "snapd snap downgraded"
        else
            warn "snap download snapd --revision=24724 failed; chromium install may not work"
        fi
        popd >/dev/null
        rm -rf "$TMPDIR_SNAP"

        # Try to pin the apt-side snapd too. If the exact pinned version isn't
        # in the apt cache, fall back to whatever 2.6x is available.
        wait_apt
        if ! sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades \
                snapd=2.63.2+22.04ubuntu0.1 2>/dev/null; then
            warn "Could not pin apt snapd to 2.63.2 exactly; the snap-side pin still applies."
        fi
        sudo snap refresh --hold snapd >/dev/null 2>&1 || true
        sudo apt-mark hold snapd >/dev/null 2>&1 || true
        sudo systemctl restart snapd.socket snapd.service || true
        sleep 2
        ok "snapd now: $(snap --version | awk '/^snapd/ {print $2}')"
    else
        ok "snapd version is Jetson-compatible; not touching it"
    fi

    if snap list chromium >/dev/null 2>&1; then
        ok "chromium snap already installed: $(snap list chromium | tail -1 | awk '{print $2}')"
    else
        log "Installing chromium via snap (this can take a few minutes)"
        if sudo snap install chromium; then
            ok "chromium installed"
        else
            warn "snap install chromium failed. Try: sudo snap install chromium --channel=stable . If it still fails after the snapd downgrade above, see the README comments at the top of the script."
        fi
    fi
fi

### -------- 6. Node.js 20 + Claude Code --------

if [[ "$INSTALL_CLAUDE_CODE" == "1" ]]; then
    if command -v node >/dev/null && node -v | grep -qE '^v(20|22|24)\.'; then
        ok "Node $(node -v) already installed"
    else
        log "Installing Node.js 20 LTS from NodeSource"
        # The NodeSource setup script is idempotent: it overwrites the sources
        # file. Safe to re-run.
        curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
        wait_apt
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs
        ok "Node $(node -v) installed"
    fi

    if command -v claude >/dev/null; then
        ok "claude already installed: $(claude --version 2>/dev/null || echo present)"
    else
        log "Installing @anthropic-ai/claude-code globally"
        sudo npm install -g @anthropic-ai/claude-code
        if command -v claude >/dev/null; then
            ok "Claude Code installed: $(claude --version 2>/dev/null || echo present)"
        else
            warn "Claude Code install ran but 'claude' is not in PATH. Check: ls -la \$(npm root -g)/@anthropic-ai/"
        fi
    fi
fi

### -------- summary + next steps --------

HOSTNAME_SHORT="$(hostname -s 2>/dev/null || hostname)"
IP_ADDR="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$IP_ADDR" ]] || IP_ADDR="<jetson-ip>"

cat <<EOF

\033[1;32m================ DONE ================\033[0m

Now reboot:    sudo reboot

After it comes back up, from your Mac:

    ssh -L 5900:localhost:5900 ${USER_NAME}@${HOSTNAME_SHORT}.local
    # or:
    ssh -L 5900:localhost:5900 ${USER_NAME}@${IP_ADDR}

then in Finder: Go > Connect to Server >  vnc://localhost

Sanity checks to run on the Jetson after reboot:
    systemctl status x11vnc
    tail -n 20 /var/log/x11vnc.log
    xrandr | head             # confirm 1920x1080
    loginctl show-session \$(loginctl | awk "/${USER_NAME}/ {print \$1; exit}") -p Type
                              # should print Type=x11

Launch things:
    chromium &
    claude

Full setup log: $LOGFILE
EOF
