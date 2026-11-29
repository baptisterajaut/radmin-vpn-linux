#!/usr/bin/env bash
# run.sh - Radmin VPN on Linux
# Usage: ./run.sh [--installer /path/to/Radmin_VPN_*.exe] [--no-ui] [--update]
#                 [--no-broadcast-routes] [--filter-ui] [--no-fix-chat] [--no-firewall]
#   --update     upgrade Radmin to the pinned version (lib.sh RADMIN_VERSION),
#                reusing the prefix so the RID registered with Famatech survives
#   --filter-ui  launch the optional GTK4 packet-filter UI (off by default)
#   --no-fix-chat  leave Qt qwindows.dll unpatched (default: patch the chat crash)
#   --no-firewall  leave the host firewall alone (default: accept inbound on the TAP)
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

# Shared diagnostics/health library (colors, check_*, dump_diagnostics).
source "$DIR/lib.sh"
filter_state_init

# ── Portability helpers ───────────────────────────────────────────────────────

_distro() {
    if command -v dnf     >/dev/null 2>&1; then printf 'fedora'
    elif command -v apt-get >/dev/null 2>&1; then printf 'debian'
    elif command -v pacman  >/dev/null 2>&1; then printf 'arch'
    elif command -v zypper  >/dev/null 2>&1; then printf 'suse'
    else printf 'unknown'; fi
}

_wine_install_hint() {
    case "$(_distro)" in
        fedora)  echo "  sudo dnf install wine winetricks  # or add the WineHQ repo for a newer version" ;;
        debian)  echo "  sudo apt install wine winetricks" ;;
        arch)    echo "  sudo pacman -S wine winetricks" ;;
        suse)    echo "  sudo zypper install wine winetricks" ;;
        *)       echo "  Install wine from: https://www.winehq.org/" ;;
    esac
}

_http_get() {
    local dest="$1" url="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fL -o "$dest" "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$dest" "$url" 2>/dev/null
    else
        return 1
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
# When launched from the AppImage, AppRun already exports WINEPREFIX and BUILD_DIR.
# Fall back to the traditional $DIR-relative paths when running directly.
export WINEPREFIX="${WINEPREFIX:-$DIR/wineprefix}"
# Disable Wine debug output to reduce memory consumption
export WINEDEBUG=-all
# Reduce glibc memory arenas to prevent fragmentation
export MALLOC_ARENA_MAX=2
RADMIN="$WINEPREFIX/drive_c/Program Files (x86)/Radmin VPN"
BUILD_DIR="${BUILD_DIR:-$DIR/build}"
TAP_DEV="radminvpn0"
CMD_FILE="/tmp/radmin_netsh_cmd"
LOG="$WINEPREFIX/drive_c/ProgramData/Famatech/Radmin VPN/service.log"
MAC_FILE="$WINEPREFIX/radmin_mac"
RELAY_PID=""
BRIDGE_PID=""
FILTER_UI_PID=""
MONITOR_PID=""
NO_UI=0
FILTER_UI=0
FIX_CHAT=1
NO_FIREWALL=0

# Parse args
INSTALLER=""
INSTALLER_EXPLICIT=""
for arg in "$@"; do
    case "$arg" in
        --installer) shift; INSTALLER="$1"; INSTALLER_EXPLICIT=1; shift ;;
        --installer=*) INSTALLER="${arg#*=}"; INSTALLER_EXPLICIT=1 ;;
        --no-ui) NO_UI=1 ;;
        --no-broadcast-routes) NO_BCAST_ROUTES=1 ;;
        --filter-ui) FILTER_UI=1 ;;
        --fix-chat) FIX_CHAT=1 ;;   # now the default, kept for old command lines
        --no-fix-chat) FIX_CHAT=0 ;;
        --no-firewall) NO_FIREWALL=1 ;;
        --update) DO_UPDATE=1 ;;
    esac
done
DO_UPDATE="${DO_UPDATE:-0}"
NO_BCAST_ROUTES="${NO_BCAST_ROUTES:-0}"

INSTALLER_URL="${RADMIN_INSTALLER_URL:-$(radmin_installer_url)}"
DOWNLOAD_DIR="${RADMIN_DATA_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/radmin-vpn-linux}"

# Find an installer, preferring the pinned build over any older .exe sitting in
# the project dir. Downloads only as a last resort — and only when called, which
# is exclusively from the install/update paths: an up-to-date prefix must never
# pull 50+ MB just to start the VPN.
ensure_installer() {
    [ -n "$INSTALLER" ] && [ -f "$INSTALLER" ] && return 0
    local name; name="$(radmin_installer_name)"
    local d
    for d in "$DIR" "$BUILD_DIR" "$DOWNLOAD_DIR"; do
        [ -f "$d/$name" ] && { INSTALLER="$d/$name"; return 0; }
    done
    # No pinned build on disk: fall back to any Radmin installer, unless we were
    # asked to update — an update to an older .exe is not an update.
    if [ "$DO_UPDATE" -eq 0 ]; then
        for d in "$DIR" "$BUILD_DIR"; do
            INSTALLER=$(find "$d" -maxdepth 1 -name 'Radmin_VPN_*.exe' -print -quit 2>/dev/null || true)
            [ -n "$INSTALLER" ] && return 0
        done
    fi
    mkdir -p "$DOWNLOAD_DIR"
    INSTALLER="$DOWNLOAD_DIR/$name"
    say "Downloading Radmin VPN $RADMIN_VERSION..."
    _http_get "$INSTALLER" "$INSTALLER_URL" \
        || { rm -f "$INSTALLER"; die "download failed (install curl or wget)"; }
}
# An explicit --installer wins, except with --update, which always means the
# pinned build unless the user pointed at a specific file themselves.
if [ "$DO_UPDATE" -eq 1 ] && [ -z "$INSTALLER_EXPLICIT" ]; then
    INSTALLER=""
fi

cleanup() {
    echo
    say "Closing Radmin VPN..."
    [ -z "${RVPN_PIDFILE:-}" ] || rm -f "$RVPN_PIDFILE"
    [ -n "$FILTER_UI_PID" ] && kill "$FILTER_UI_PID" 2>/dev/null || true
    wineserver -k 2>/dev/null || true
    [ -n "$MONITOR_PID" ] && kill "$MONITOR_PID" 2>/dev/null || true
    [ -n "$BRIDGE_PID" ] && kill "$BRIDGE_PID" 2>/dev/null || true
    [ -n "$RELAY_PID" ] && kill "$RELAY_PID" 2>/dev/null || true
    [ "$NO_FIREWALL" -eq 1 ] || firewall_close "$TAP_DEV"
    sudo ip link delete "$TAP_DEV" 2>/dev/null || true
    rm -f "$CMD_FILE" "${CMD_FILE}.proc" /tmp/rvpn_b2d /tmp/rvpn_d2b \
          /tmp/rvpn_d2b_high /tmp/rvpn_d2b_low /tmp/rvpn_mac
    ufw_report "$TAP_DEV" || true   # after the teardown: a failure here must not skip it
    # Collect a debug bundle of everything captured this run.
    if [ "${RVPN_DEBUG:-0}" = "1" ]; then
        BUND="/tmp/rvpn_debug_$(date +%Y%m%d_%H%M%S)"
        mkdir -p "$BUND" 2>/dev/null || true
        cp /tmp/radmin_*.log "$BUND/" 2>/dev/null || true
        cp "$RVPN_FILTER_FILE" "$BUND/" 2>/dev/null || true
        iconv -f UTF-16LE -t UTF-8 "$LOG" > "$BUND/service.log.txt" 2>/dev/null || cp "$LOG" "$BUND/service.log" 2>/dev/null || true
        cp "$WINEPREFIX/drive_c/radmin_crash.log"      "$BUND/" 2>/dev/null || true
        cp "$WINEPREFIX/drive_c/radmin_hook_debug.log" "$BUND/" 2>/dev/null || true
        cp "$WINEPREFIX/drive_c/radmin_driver.log" /tmp/radmin_driver.log "$BUND/" 2>/dev/null || true
        {
            echo "== ip addr =="; ip addr 2>&1
            echo; echo "== ip route =="; ip route 2>&1
            echo; echo "== ip -s link show $TAP_DEV =="; ip -s link show "$TAP_DEV" 2>&1
        } > "$BUND/net_state.txt" 2>&1 || true
        { dmesg 2>/dev/null || sudo dmesg 2>/dev/null; } | tail -150 > "$BUND/dmesg_tail.txt" 2>/dev/null || true
        echo ""
        say "Debug bundle saved to: $BUND"
        if [ -s "$WINEPREFIX/drive_c/radmin_crash.log" ]; then
            warn "CRASH captured — summary:"
            grep -E 'CRASH|code=0x|access-violation|  #0[0-3] ' "$WINEPREFIX/drive_c/radmin_crash.log" | tail -12
        fi
    fi
    filter_state_cleanup   # after the debug bundle, which copies the filter file
}
trap cleanup EXIT
# AppImage --quit sends SIGTERM here; bash still runs the EXIT trap on it (#44).
# CBA: only the AppImage sets RVPN_PIDFILE; a source checkout stops with Ctrl+C.
[ -z "${RVPN_PIDFILE:-}" ] || echo "$$" > "$RVPN_PIDFILE"

say "Radmin VPN for Linux"

# Prerequisites
_missing=""
command -v wine       >/dev/null || _missing="$_missing wine"
command -v wineserver >/dev/null || _missing="$_missing wineserver"
command -v python3    >/dev/null || _missing="$_missing python3"
command -v ip         >/dev/null || _missing="$_missing ip(iproute2)"
if [ -n "$_missing" ]; then
    echo "[-] Missing dependencies:$_missing" >&2
    _wine_install_hint
    exit 1
fi
if [ -z "${RADMIN_SUDO_PRIMED:-}" ]; then
    sudo -v || die "insufficient permissions (sudo required for the TAP device)"
fi

# Wine version gate: requires >= 11.0 for overlapped I/O semantics.
WINE_VERSION_STR=$(wine_version_str || echo '?')
WINE_MAJOR=$(wine_major || echo 0)
if [ -n "${APPIMAGE:-}" ]; then
    say "Wine (bundled): $WINE_VERSION_STR"
elif ! [ "${WINE_MAJOR:-0}" -ge 11 ] 2>/dev/null; then
    echo "[-] Wine $WINE_VERSION_STR too old — requires Wine >= 11.0." >&2
    echo "    Update wine-staging, or use the AppImage with Wine 11.x bundled." >&2
    _wine_install_hint
    exit 1
else
    say "Wine: $WINE_VERSION_STR"
fi

# Warn about SELinux (Fedora/RHEL) — can silently block tap_bridge and Wine pipes
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    warn "SELinux Enforcing detected. If startup fails, try:"
    echo "  sudo setsebool -P allow_execmod on"
    echo "  sudo chcon -t bin_t \"$BUILD_DIR/tap_bridge\""
fi

# 1. Kill any previous Wine session
# Kill wine processes before the server so they exit cleanly rather than
# crashing mid-cleanup (a crashing wine process can trigger DispatchCleanup
# while Wine's internal state is already being torn down → ntdll crash).
pkill -f "RvControlSvc|RvRvpnGui|rvpn_launcher" 2>/dev/null || true
sleep 0.3
wineserver -k 2>/dev/null || true

# 1b. Repair anything a previous version left poisoned, while the prefix is
# quiet and BEFORE the first wine invocation. Both are no-ops on a clean setup.
#   - RvNetMP60 registered in the prefix makes every app started there crash on
#     ndis.sys!NdisInitializeReadWriteLock (issue #12).
#   - winemenubuilder-written .desktop entries redirect the host's Windows file
#     associations into our prefix, breaking the user's other Wine apps.
scrub_ndis_driver
purge_hijacked_desktop_entries

# Configure wineserver to use less memory
wineserver -p 2>/dev/null || true

# Run the Radmin installer into $WINEPREFIX. Used both for the first install and
# for --update: the installer upgrades in place, so the prefix — and with it the
# RID registered with Famatech — survives an upgrade.
install_radmin() {
    ensure_installer
    if [ -z "$INSTALLER" ] || [ ! -f "$INSTALLER" ]; then
        die "installer not found"
    fi
    # Covers every path ensure_installer can take: fresh download, cached copy,
    # --installer, and the any-version fallback.
    if ! verify_installer "$INSTALLER"; then
        # Drop our own poisoned cache so the next run refetches, but never delete
        # a file the user pointed us at themselves.
        case "$INSTALLER" in
            "$DOWNLOAD_DIR"/*)
                rm -f -- "$INSTALLER"
                die "installer failed verification; cached copy removed — re-run to download it again" ;;
            *)
                die "installer failed verification — refusing to run it" ;;
        esac
    fi
    mkdir -p "$WINEPREFIX"
    wineboot --init 2>/dev/null
    if command -v winetricks >/dev/null 2>&1; then
        winetricks -q d3dcompiler_47 d3dx11_43 dxvk 2>/dev/null || true
    fi
    wineserver -k 2>/dev/null || true
    say "Running installer..."
    wine "$INSTALLER" /VERYSILENT /NORESTART 2>/dev/null || true
    say "Waiting for installer to finish..."
    for _ in $(seq 1 30); do
        sleep 0.5
        [ -f "$RADMIN/RvControlSvc.exe" ] && break
    done
    if [ ! -f "$RADMIN/RvControlSvc.exe" ]; then
        die "installation failed"
    fi
    wineserver -k 2>/dev/null || true
    # The installer registers the real NDIS miniport. Remove it offline, before
    # any further wine command boots the prefix and loads it (issue #12).
    scrub_ndis_driver
    wine reg add "HKLM\\SYSTEM\\CurrentControlSet\\Services\\RvControlSvc" /v Start /t REG_DWORD /d 4 /f > /dev/null 2>&1 || true
    wineserver -k 2>/dev/null || true
    # Belt and braces: if winemenubuilder ran despite the override, undo it now
    # rather than one launch later.
    purge_hijacked_desktop_entries
}

# 2. Install Radmin if not present, or upgrade it on --update
INSTALLED_VERSION="$(radmin_installed_version)"
if [ ! -f "$RADMIN/RvControlSvc.exe" ]; then
    say "Installing Radmin VPN $RADMIN_VERSION (first run — this takes a moment)..."
    install_radmin
    INSTALLED_VERSION="$(radmin_installed_version)"
    good "Radmin VPN ${INSTALLED_VERSION:-$RADMIN_VERSION} installed"
elif [ "$DO_UPDATE" -eq 1 ]; then
    if [ -n "$INSTALLED_VERSION" ] && ! version_gt "$RADMIN_VERSION" "$INSTALLED_VERSION"; then
        good "Radmin VPN $INSTALLED_VERSION is already current — nothing to update"
    else
        say "Updating Radmin VPN ${INSTALLED_VERSION:-?} → $RADMIN_VERSION (prefix and RID are kept)..."
        install_radmin
        INSTALLED_VERSION="$(radmin_installed_version)"
        good "Radmin VPN updated to ${INSTALLED_VERSION:-$RADMIN_VERSION}"
    fi
elif [ -n "$INSTALLED_VERSION" ] && version_gt "$RADMIN_VERSION" "$INSTALLED_VERSION"; then
    # Radmin's own updater would otherwise push this mid-session and take the
    # running service down with it — better we do it, stopped and in control.
    warn "Radmin VPN $INSTALLED_VERSION installed, $RADMIN_VERSION validated — run './run.sh --update' to upgrade (keeps your prefix and RID)"
fi

install_components

# (the real NDIS driver is scrubbed offline in step 1b, before any wine call)

if [ -f "$MAC_FILE" ]; then
    ADAPTER_MAC=$(cat "$MAC_FILE")
else
    ADAPTER_MAC=$(printf '02:%02x:%02x:%02x:%02x:%02x' \
        $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)))
    echo "$ADAPTER_MAC" > "$MAC_FILE"
    good "Generated adapter MAC: $ADAPTER_MAC"
fi
# Write raw 6 bytes for driver to read
printf '%b' "$(echo "$ADAPTER_MAC" | sed 's/://g; s/../\\x&/g')" > /tmp/rvpn_mac

say "Creating TAP device..."
sudo modprobe tun 2>/dev/null || true
sudo ip link delete "$TAP_DEV" 2>/dev/null || true
tap_create "$TAP_DEV" "$ADAPTER_MAC"
sudo ip link set "$TAP_DEV" up
# Enable multicast support for IGMP/Minecraft LAN
sudo ip link set "$TAP_DEV" multicast on
sudo ip link set "$TAP_DEV" allmulticast on
# Disable reverse-path filtering — VPN peers have IPs from 26.x.x.x but
# the kernel may not find a matching route back, causing it to drop replies.
sudo sysctl -w "net.ipv4.conf.$TAP_DEV.rp_filter=0" >/dev/null 2>&1 || true
sudo sysctl -w "net.ipv4.conf.$TAP_DEV.accept_local=1" >/dev/null 2>&1 || true
# Host firewall: accept inbound on the TAP for this session (lib.sh, #34/#35).
if [ "$NO_FIREWALL" -eq 1 ]; then
    say "--no-firewall: host firewall left as is"
else
    FW_OPENED="$(firewall_open "$TAP_DEV")"
    [ -z "$FW_OPENED" ] || good "Firewall: inbound on $TAP_DEV accepted ($FW_OPENED) — --no-firewall to skip"
    OLD_RULES="$(legacy_filter_rules_clear)"
    [ "${OLD_RULES:-0}" -eq 0 ] || good "Removed $OLD_RULES leftover rvpn-filter iptables rule(s) from an older version"
fi
sudo ip maddr add 224.0.2.60 dev "$TAP_DEV" 2>/dev/null || true
# Minecraft Java "Open to LAN" announces on multicast 224.0.2.60:4445 (TTL=1).
# With no IP_MULTICAST_IF set, the kernel picks the multicast egress interface
# from the routing table — i.e. the default route, NOT the VPN adapter — so the
# announcement never enters the tunnel, and the browsing client's
# joinGroup(ifindex=0) lands on the wrong interface too. A /32 route pins BOTH
# egress and the group join onto the TAP. This is interface *selection*, not
# forwarding, so TTL=1 survives (no decrement). Scoped to the single Minecraft
# group so nothing else (mDNS, SSDP, Chromecast…) is disturbed. See issue #17.
# CBA: Java only. Bedrock uses broadcast 255.255.255.255:19132 — that needs a
# udp-broadcast-relay-redux-style reflector, not a route.
sudo ip route add 224.0.2.60/32 dev "$TAP_DEV" 2>/dev/null || true
# Prevent NetworkManager/avahi from cycling the VPN adapter's addresses.
# NM treats the TAP as an external device and periodically re-configures it;
# each address cycle triggers an NDIS adapter-removal event inside Wine,
# which causes DispatchCleanup to fire and crash (0xc0000005 in ntdll).
sudo nmcli device set "$TAP_DEV" managed no 2>/dev/null || true
good "TAP $TAP_DEV up (MAC=$ADAPTER_MAC)"

say "Starting tap_bridge..."
pkill -f tap_bridge 2>/dev/null || true
rm -f /tmp/rvpn_b2d /tmp/rvpn_d2b /tmp/rvpn_d2b_high /tmp/rvpn_d2b_low
"$BUILD_DIR/tap_bridge" > /tmp/radmin_bridge.log 2>&1 &
BRIDGE_PID=$!
for _ in $(seq 1 10); do
    [ -p /tmp/rvpn_b2d ] && [ -p /tmp/rvpn_d2b_low ] && break
    sleep 0.1
done
if [ ! -p /tmp/rvpn_b2d ] || [ ! -p /tmp/rvpn_d2b_low ]; then
    die "tap_bridge failed to create FIFOs"
fi
good "tap_bridge running (pid=$BRIDGE_PID)"

say "Detecting TAP adapter GUID..."
# `|| true` is load-bearing (issue #26): we run under `set -euo pipefail`, and grep
# exits 1 when wmic doesn't list the adapter — pipefail propagates it, the failed
# assignment kills the script, and the EXIT trap tears everything down printing
# only "Closing Radmin VPN...". That made the md5 fallback just below unreachable
# in exactly the case it exists for, and turned a cosmetic wmic gap into a silent
# no-start on Wine 11.15. `timeout` expiring (124) took the same path.
TAP_GUID=$(timeout 10 wine wmic path Win32_NetworkAdapter get Name,GUID \
    | grep "$TAP_DEV" | awk '{print $1}' | tr -d '\r' || true)
if [ -z "$TAP_GUID" ]; then
    TAP_GUID="{$(echo "$ADAPTER_MAC" | sed 's/://g' | md5sum | cut -c1-8)-$(echo "$ADAPTER_MAC" | sed 's/://g' | md5sum | cut -c9-12)-4$(echo "$ADAPTER_MAC" | sed 's/://g' | md5sum | cut -c13-16)-$(echo "$ADAPTER_MAC" | sed 's/://g' | md5sum | cut -c17-20)-$(echo "$ADAPTER_MAC" | sed 's/://g' | md5sum | cut -c21-32)}"
fi
good "TAP GUID: $TAP_GUID"

say "Configuring registry..."
{
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}\0099" /v NetCfgInstanceId /t REG_SZ /d "$TAP_GUID" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}\0099" /v MatchingDeviceId /t REG_SZ /d "${TAP_GUID}\\RvNetMP60" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Network\{4d36e972-e325-11ce-bfc1-08002be10318}\\${TAP_GUID}\Connection" /v Name /t REG_SZ /d "Radmin VPN" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Control\Network\{4d36e972-e325-11ce-bfc1-08002be10318}\\${TAP_GUID}\Connection" /v PnpInstanceID /t REG_SZ /d "ROOT\NET\0099" /f
wine reg add "HKLM\Software\Wow6432Node\Famatech\RadminVPN\1.0\Firewall" /v AdapterId /t REG_SZ /d "$TAP_GUID" /f
wine reg add "HKLM\SOFTWARE\Famatech\RadminVPN\1.0\Registration" /f
# Persist the winemenubuilder kill inside the prefix too, so a launch that does
# not come from run.sh (a stale .desktop, a manual `wine` call) can never
# re-hijack the host's file associations.
wine reg add "HKCU\Software\Wine\DllOverrides" /v winemenubuilder.exe /t REG_SZ /d "" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v DisplayName /t REG_SZ /d "Radmin VPN TAP Bridge" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v ImagePath /t REG_EXPAND_SZ /d "C:\windows\system32\drivers\rvpnnetmp.sys" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Start /t REG_DWORD /d 2 /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Type /t REG_DWORD /d 1 /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v Group /t REG_SZ /d "NDIS" /f
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\rvpnnetmp" /v ErrorControl /t REG_DWORD /d 0 /f
# Disable SCM auto-start for RvControlSvc, EVERY launch (issue #16, yuxiaole-bili).
# Setting this only at install time leaves Start=2 on any prefix installed by an
# older run.sh or re-installed since: Wine's SCM then spawns a second, UNHOOKED
# "RvControlSvc.exe /service" alongside rvpn_launcher's hooked "/run" instance.
# The two contend for the virtual adapter and the hooked one never reaches ready.
wine reg add "HKLM\SYSTEM\CurrentControlSet\Services\RvControlSvc" /v Start /t REG_DWORD /d 4 /f || true
} > /dev/null 2>&1
# Cleared before the wineserver boot below, which is when the driver opens it.
rm -f /tmp/radmin_driver.log

wineserver -k 2>/dev/null || true
# Must come before the first `wine` below, which would otherwise boot a wineserver
# without the SO_REUSEPORT shim and break every 2.1 peer connect (#24).
boot_wineserver
wine reg add "HKLM\\System\\CurrentControlSet\\Control\\Session Manager\\Memory Management" /v SystemPages /t REG_DWORD /d 0xFFFFFFFF /f > /dev/null 2>&1
wine reg add "HKLM\\System\\CurrentControlSet\\Control\\Session Manager\\Memory Management" /v ClearPageFileAtShutdown /t REG_DWORD /d 0 /f > /dev/null 2>&1
wine reg add "HKLM\\System\\CurrentControlSet\\Control\\Session Manager\\Memory Management" /v LargeSystemCache /t REG_DWORD /d 1 /f > /dev/null 2>&1
good "Registry configured"

# 8. Start netsh relay
# Strict allowlist, never a shell: see netsh_relay in lib.sh.
netsh_relay "$CMD_FILE" "$TAP_DEV" 0.1 &
RELAY_PID=$!

# 9. Clear old logs
# NOT /tmp/radmin_driver.log here: the driver opened it at the wineserver boot
# triggered above, so removing it now just unlinks a live inode — the driver keeps
# writing into a file nobody can see, and every report comes back with an empty
# driver log (#16). It is cleared before that boot instead, see step 7.
rm -f "$LOG" "$WINEPREFIX/drive_c/radmin_driver.log"

# Maximum-logging debug mode (RVPN_DEBUG=1): capture service + GUI crash
# backtraces and a full state bundle on exit. Negligible normal-path overhead
# (no +relay), so the crash still reproduces with original timing.
RVPN_DEBUG="${RVPN_DEBUG:-0}"
if [ "$RVPN_DEBUG" = "1" ]; then
    rm -f "$WINEPREFIX/drive_c/radmin_crash.log" "$WINEPREFIX/drive_c/radmin_hook_debug.log"
    # AeDebug: auto-attach winedbg on any unhandled crash (belt-and-suspenders
    # alongside the in-process vectored handler in adapter_hook.dll).
    wine reg add "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug" /v Auto     /t REG_SZ /d 1                    /f >/dev/null 2>&1 || true
    wine reg add "HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion\\AeDebug" /v Debugger /t REG_SZ /d "winedbg --auto %ld %ld" /f >/dev/null 2>&1 || true
    # Force GUI under winedbg so RvRvpnGui faults dump a full symbolized bt.
    RVPN_GUI_WINEDBG=1
    say "RVPN_DEBUG=1 — maximum logging active (service+GUI crash capture + bundle on exit)"
fi

# Force native netsh.exe: wine-staging 11.x prefers its builtin stub even when a
# native PE sits in syswow64, so our wrapper would be skipped. Deferred to here
# so the install-phase firewall CA can use Wine's builtin stub (our wrapper
# doesn't exist until step 3 copies it).
# Appends to the base overrides lib.sh already exported (mscoree/mshtml off,
# winemenubuilder disabled) — never replace them, the winemenubuilder kill must
# survive for every wine invocation.
export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}netsh.exe=n"

# Note: the CSetupAdapter dangling-INetwork crash (joining a network with many
# networks active) is fixed at runtime by adapter_hook.dll's release guard
# (install_release_guard), injected before RvControlSvc starts. No static patch
# of RvControlSvc.exe is needed.

say "Starting Radmin VPN service..."
# adapter_hook logs in APPEND mode and is never truncated, so a stale file makes
# the diagnostics block a concatenation of several runs (different builds
# included) — which has already sent bug triage down the wrong path. One run, one
# log.
rm -f "$WINEPREFIX/drive_c/radmin_hook_debug.log"
cd "$RADMIN"
# Service Wine debug channels: silent by default, +seh backtrace when debugging.
_svc_winedebug="-all"
[ "$RVPN_DEBUG" = "1" ] && _svc_winedebug="+seh,+tid,+pid"
# rvpn_dnsfix.so short-circuits reverse DNS of private addresses at the glibc
# layer (issue #16): the ROL connector PTR-resolves every local candidate it
# gathers, and on a host whose resolver black-holes RFC1918 PTR that stalls for
# minutes — registered, never ready. On the affected hosts the lookup is issued
# by Wine's Unix side, out of reach of any hook inside adapter_hook.dll.
# Subshell so LD_PRELOAD applies to the service only, never to the GUI or the
# filter UI started later; guarded so a missing .so cannot break the launch.
(
    if [ -f "$BUILD_DIR/rvpn_dnsfix.so" ]; then
        # Copy to /tmp to avoid LD_PRELOAD parsing issues when BUILD_DIR contains spaces.
        cp -f "$BUILD_DIR/rvpn_dnsfix.so" /tmp/rvpn_dnsfix.so
        # Prepend, never overwrite: gamemode/mangohud/obs-vkcapture users have
        # their own LD_PRELOAD and would silently lose it for this process.
        export LD_PRELOAD="/tmp/rvpn_dnsfix.so${LD_PRELOAD:+:$LD_PRELOAD}"
    else
        warn "rvpn_dnsfix.so missing — private reverse-DNS stalls are not mitigated"
    fi
    export WINEDEBUG="$_svc_winedebug" WINE_LARGE_ADDRESS_AWARE=1
    exec wine rvpn_launcher.exe /run
) > /tmp/radmin_service.log 2>&1 &

# Patch Qt's qwindows.dll to survive malformed font name-table offsets that Wine
# returns for some host fonts (the chat-crash root cause). Idempotent: re-running
# detects an already-patched dll. On by default (issue #31: an incoming chat
# message closed Radmin); the dll is the same in 2.0.4899.9 and 2.1.4951.1, and the
# patch refuses any other build. --no-fix-chat restores the original.
QWIN="$RADMIN/platforms/qwindows.dll"
if [ "$FIX_CHAT" -eq 1 ]; then
    if [ -f "$DIR/patch_qwindows_font.py" ] && [ -f "$QWIN" ]; then
        python3 "$DIR/patch_qwindows_font.py" "$QWIN" >/dev/null 2>&1 \
            && good "chat fix applied (qwindows.dll patched)" \
            || warn "qwindows.dll patch failed — chat may crash (--no-fix-chat to silence)"
    fi
elif [ -f "$QWIN.orig" ]; then
    mv -f "$QWIN.orig" "$QWIN" && say "--no-fix-chat: original qwindows.dll restored"
fi

# GUI launch.
#
# Chat crash root cause (confirmed via Wine backtrace + IAT disasm): the crash is
# an access violation (0xc0000005) inside Qt5Core!QString::fromUtf16 at +0x1D, the
# size<0 NUL-scan path (cmp word [ecx],ax). It is NOT the OpenGL scenegraph -- the
# app calls fromUtf16/fromWCharArray on a UTF-16 pointer that is non-NULL but
# points to freed/garbage memory. On Windows that page stays committed (garbage,
# no crash); under Wine it is unmapped -> fault. See debug knobs below to capture
# the exact caller.
#
#   RVPN_GUI_DEBUG=1    -> un-silence Wine; unhandled exception backtrace to
#                          /tmp/radmin_gui.log (WINE_GUI_DEBUG overrides channels).
#   RVPN_GUI_WINEDBG=1  -> run the GUI under `winedbg --auto` so the crash prints a
#                          FULL symbolized backtrace (module+offset+return addrs)
#                          to /tmp/radmin_gui.log before run.sh cleanup tears Wine
#                          down. Use this to identify the crashing call site.
#   QT_QUICK_BACKEND    -> e.g. "software" to force raster (unrelated to this bug,
#                          left unset by default now).
GUI_PID=""
start_gui() {
    [ -n "${QT_QUICK_BACKEND:-}" ] && export QT_QUICK_BACKEND
    _gui_winedebug="-all"
    if [ "${RVPN_GUI_DEBUG:-0}" = "1" ]; then
        _gui_winedebug="${WINE_GUI_DEBUG:-+seh,+tid}"
    fi
    if [ "${RVPN_GUI_WINEDBG:-0}" = "1" ]; then
        # Batch-drive winedbg over stdin: "c" runs the GUI; on an unhandled fault
        # winedbg regains control and we dump backtraces, then quit. Captures the
        # crashing call site (module+offset+return addresses) to /tmp/radmin_gui.log.
        printf 'c\ninfo share\nbt\nbt all\nquit\n' \
            | WINEDEBUG=-all winedbg "C:\\Program Files (x86)\\Radmin VPN\\RvRvpnGui.exe" \
            > /tmp/radmin_gui.log 2>&1 &
    else
        LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe \
            WINEDEBUG="$_gui_winedebug" \
            wine RvRvpnGui.exe > /tmp/radmin_gui.log 2>&1 &
    fi
    GUI_PID=$!
}

# VPN IP once the service log shows "adapter ready", empty before that.
read_vpn_ip() {
    printf '%s' "$1" | python3 -c "
import sys, re
lines = sys.stdin.read().strip().split('\n')
has_ready = any('adapter ready' in l for l in lines)
if has_ready:
    for l in reversed(lines):
        if 'Registered as' in l or ('IP:' in l and '0.0.0.0' not in l):
            m = re.search(r'26\.\d+\.\d+\.\d+', l)
            if m: print(m.group()); break
" 2>/dev/null
}

say "Waiting for service to become ready..."
SERVICE_START=$(date +%s)
POWERED_OFF=0
vpn_ip=""
for _ in $(seq 1 60); do
    sleep 0.5
    if [ -f "$LOG" ]; then
        log_txt=$(iconv -f UTF-16LE -t UTF-8 "$LOG" 2>/dev/null || true)
        # Radmin VPN 1.4 registers the adapter but never reaches "ready" under
        # our shim — detect early and bail with a clear message.
        if printf '%s' "$log_txt" | grep -qE 'Service version: *1\.4'; then
            ver=$(printf '%s' "$log_txt" | grep -oE 'Service version: *[0-9.]+' | head -n1)
            echo ""
            echo "[-] Unsupported version ($ver). Use Radmin VPN 2.0.x or later."
            echo "    ./run.sh --update      # upgrades in place, keeps your prefix and RID"
            exit 1
        fi
        vpn_ip=$(read_vpn_ip "$log_txt")
        if [ -n "$vpn_ip" ]; then
            break
        fi
        # Radmin persists its power switch: switched off last time, it stays off
        # and never reaches "ready" until someone clicks the power button (#37).
        if grep -q 'powered off before shutdown' <<< "$log_txt"; then
            POWERED_OFF=1
            break
        fi
    fi
    pgrep -f RvControlSvc >/dev/null || {
        dump_diagnostics "Service started then died (waited $(( $(date +%s) - SERVICE_START ))s)"
        die "service exited"
    }
done

# Powered off: the button lives in the GUI, so start it now instead of after
# "ready", then wait for the user to switch Radmin on — no timeout.
if [ -z "${vpn_ip:-}" ] && [ "$POWERED_OFF" -eq 1 ]; then
    [ "$NO_UI" -eq 0 ] || die "Radmin is switched off and --no-ui has no power button. Run once without --no-ui and switch it on."
    warn "Radmin is switched off (it remembers that from last time) — click the power button in the Radmin window"
    say "Starting GUI..."
    start_gui
    # CBA: any GUI exit here ends the session, even a crash the main loop below
    # would restart once; switch on first, crash-tolerance applies after.
    while [ -z "$vpn_ip" ]; do
        sleep 1
        kill -0 "$GUI_PID" 2>/dev/null || die "GUI closed before Radmin was switched on"
        pgrep -f RvControlSvc >/dev/null || {
            dump_diagnostics "Service died while switched off"
            die "service exited"
        }
        vpn_ip=$(read_vpn_ip "$(iconv -f UTF-16LE -t UTF-8 "$LOG" 2>/dev/null || true)")
    done
fi

if [ -z "${vpn_ip:-}" ]; then
    dump_diagnostics "Service alive but never became ready (timed out after $(( $(date +%s) - SERVICE_START ))s)"
    die "Service never reported ready — see diagnostics above."
fi
good "Adapter ready — VPN IP: $vpn_ip"

if [ -n "$vpn_ip" ]; then
    sudo ip addr add "$vpn_ip/8" dev "$TAP_DEV" 2>/dev/null || true
    sudo ip link set "$TAP_DEV" up 2>/dev/null || true
fi
sudo ip route replace 26.0.0.0/8 dev "$TAP_DEV"
good "Route: 26.0.0.0/8 → $TAP_DEV"
if [ "$NO_BCAST_ROUTES" = "0" ]; then
    sudo ip route append 255.255.255.255/32 dev "$TAP_DEV" metric 0 2>/dev/null || true
    sudo ip route append 224.0.0.0/4        dev "$TAP_DEV" metric 0 2>/dev/null || true
    good "Routes: broadcast + multicast IPv4 → $TAP_DEV (--no-broadcast-routes to skip)"
fi

if [ "$NO_UI" -eq 0 ]; then
    # Already running if it was started early to reach the power button.
    [ -n "$GUI_PID" ] || { say "Starting GUI..."; start_gui; }
else
    say "--no-ui: GUI not launched (service runs headless)"
fi

# Packet-filter UI is opt-in via --filter-ui (and never with --no-ui).
if [ "$FILTER_UI" -eq 1 ] && [ "$NO_UI" -eq 0 ] && [ -x "$BUILD_DIR/rvpn_filter_ui" ]; then
    "$BUILD_DIR/rvpn_filter_ui" > /tmp/radmin_filter_ui.log 2>&1 &
    FILTER_UI_PID=$!
fi

good "Radmin VPN running — close the GUI or press Ctrl+C to stop."


# A GUI that dies must not take a working tunnel with it. Closing the window
# yourself exits 0 and still shuts everything down (the documented behaviour); a
# crash exits non-zero, and then we restart the GUI once and otherwise keep the
# VPN up headless. Radmin's own updater is the usual killer here: it runs a newer
# installer inside the live prefix, which kills the GUI and faults the service.
GUI_RESTARTED=0
while [ -n "$GUI_PID" ]; do
    _gui_rc=0
    wait "$GUI_PID" || _gui_rc=$?
    [ "$_gui_rc" -eq 0 ] && break          # user closed the window → normal exit
    if [ "$GUI_RESTARTED" -eq 0 ]; then
        warn "GUI exited abnormally (code $_gui_rc) — VPN stays up, restarting the GUI once"
        GUI_RESTARTED=1
        start_gui
    else
        warn "GUI crashed again (code $_gui_rc) — continuing headless, VPN still up. Ctrl+C to stop."
        warn "See /tmp/radmin_gui.log. If it mentions an installer under AppData\\Local\\Temp,"
        warn "Radmin's auto-updater is the cause: turn off 'Automatic updates' in the GUI settings,"
        warn "or upgrade in a controlled way with './run.sh --update'."
        GUI_PID=""
    fi
done
if [ -z "$GUI_PID" ]; then
    # Headless (either --no-ui or a GUI that gave up): block on the service so
    # cleanup (trap) still fires on Ctrl+C / service exit.
    wait || true
fi
