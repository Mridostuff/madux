#!/usr/bin/env bash
# Madux installer: Madium (Windows) on Linux under Wine, with the TLS bridge
# that Madium's server certificate needs and a launcher that re-patches the
# app after every Madium update.
#
# Usage:
#   ./install.sh                 # downloads the Madium installer from the server
#   ./install.sh /path/to/Installer-1.1.2.exe
#
# Optional environment:
#   MADUX_HOME    install root        (default ~/.local/share/madux)
#   MADUX_PREFIX  wine prefix         (default $MADUX_HOME/prefix)
#   MADUX_PROTON  Proton GE tree     (default $MADUX_HOME/proton/GE-Proton11-19-x86_64)
#   MADUX_WINE    wine binary        (default $MADUX_PROTON/files/bin/wine, else wine)
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
REPO_SLUG="${MADUX_REPO:-Mridostuff/madux}"
# When piped (curl ... | bash) there are no sibling files next to the script.
# Fetch the repo once into a temp dir and run from there.
if [ ! -d "$SRC/bridge" ]; then
    TMP_SRC="$(mktemp -d)"
    trap 'rm -rf "$TMP_SRC"' EXIT
    curl -fsSL "https://github.com/$REPO_SLUG/archive/refs/heads/main.tar.gz" \
        | tar -xz -C "$TMP_SRC"
    SRC="$TMP_SRC/madux-main"
fi
MADUX_HOME="${MADUX_HOME:-$HOME/.local/share/madux}"
PREFIX="${MADUX_PREFIX:-$MADUX_HOME/prefix}"
PROTON="${MADUX_PROTON:-$MADUX_HOME/proton/GE-Proton11-19-x86_64}"
BRIDGE_DIR="$MADUX_HOME/bridge"
CACHE="$MADUX_HOME/cache"
INSTALLER="${1:-}"

log() { printf '[madux] %s\n' "$*"; }
die() { printf '[madux] error: %s\n' "$*" >&2; exit 1; }

for tool in python3 curl unzip tar; do
    command -v "$tool" >/dev/null || die "missing required tool: $tool"
done

if [ -n "${MADUX_WINE:-}" ]; then
    WINE="$MADUX_WINE"
elif [ -x "$PROTON/files/bin/wine" ]; then
    WINE="$PROTON/files/bin/wine"
elif command -v wine >/dev/null; then
    WINE="$(command -v wine)"
else
    die "no wine found. Install wine, or put a Proton GE tree at $PROTON"
fi
log "using wine: $WINE"

export WINEPREFIX="$PREFIX"
export WINEARCH=win64
if [ -x "$PROTON/files/bin/wine" ]; then
    export LD_LIBRARY_PATH="$PROTON/files/lib/x86_64-linux-gnu:$PROTON/files/lib/i386-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

mkdir -p "$MADUX_HOME" "$CACHE" "$BRIDGE_DIR"

# --- Madium installer -----------------------------------------------------
if [ -z "$INSTALLER" ] || [ ! -f "$INSTALLER" ]; then
    INSTALLER="$(ls "$CACHE"/Installer-*.exe 2>/dev/null | sort -V | tail -1 || true)"
    if [ -z "$INSTALLER" ]; then
        VER="$(curl -sk -m 15 https://165.245.199.89/endpoints/madiumversion \
            | python3 -c 'import json,sys; print(json.load(sys.stdin)["Versions"]["Installer"])' 2>/dev/null || echo 1.1.2)"
        INSTALLER="$CACHE/Installer-$VER.exe"
        log "downloading Madium installer $VER"
        curl -skL --retry 3 -m 300 -o "$INSTALLER" "https://165.245.199.89/Installer-$VER.exe" \
            || die "couldn't download the Madium installer"
    fi
fi
[ -f "$INSTALLER" ] || die "Madium installer not found"
if [ "$(basename "$INSTALLER")" = "Installer-1.1.2.exe" ]; then
    SUM="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$INSTALLER")"
    [ "$SUM" = "9d5b3be1f5525dc84ae008563f0131e6c1af40f9c73febdd4746aec078359bee" ] \
        || die "installer checksum mismatch"
fi
log "installer: $INSTALLER"

# --- prefix ---------------------------------------------------------------
if [ ! -d "$PREFIX/drive_c" ]; then
    log "creating prefix at $PREFIX"
    "$WINE" wineboot -u >/dev/null 2>&1 || true
fi
"$WINE" wineboot -u >/dev/null 2>&1 || true

MADIUM_DIR="$PREFIX/drive_c/users/${USER}/AppData/Local/Madium"
MADIUM_EXE="$MADIUM_DIR/Bin/Madium.exe"

# --- dependencies ---------------------------------------------------------
fetch() { # url dest
    [ -f "$2" ] || curl -fsSL --retry 3 -o "$2" "$1"
}

VC_X64="$CACHE/vc_redist.x64.exe"
VC_X86="$CACHE/vc_redist.x86.exe"
WEBVIEW="$CACHE/webview2.exe"
DOTNET="$CACHE/dotnet-8.exe"
NET48="$CACHE/net48.exe"
fetch "https://aka.ms/vc14/vc_redist.x64.exe" "$VC_X64"
fetch "https://aka.ms/vc14/vc_redist.x86.exe" "$VC_X86"
fetch "https://go.microsoft.com/fwlink/p/?LinkId=2124703" "$WEBVIEW"
fetch "https://aka.ms/dotnet/8.0/windowsdesktop-runtime-win-x64.exe" "$DOTNET"
fetch "https://go.microsoft.com/fwlink/?linkid=2088631" "$NET48"

log "installing WebView2, .NET and VC++ runtimes (quiet, give it a few minutes)"
"$WINE" "$WEBVIEW" /silent /install >/dev/null 2>&1 || true
"$WINE" "$DOTNET" /install /quiet /norestart >/dev/null 2>&1 || true
"$WINE" "$NET48" /q /norestart >/dev/null 2>&1 || true
"$WINE" "$VC_X64" /install /quiet /norestart >/dev/null 2>&1 || true
"$WINE" "$VC_X86" /install /quiet /norestart >/dev/null 2>&1 || true

# Roblox's Direct3D path needs the vkd3d DLLs that Proton ships.
if [ -d "$PROTON/files/lib/vkd3d/x86_64-windows" ]; then
    cp "$PROTON/files/lib/vkd3d/x86_64-windows/"*.dll "$PREFIX/drive_c/windows/system32/" 2>/dev/null || true
    cp "$PROTON/files/lib/vkd3d/i386-windows/"*.dll "$PREFIX/drive_c/windows/syswow64/" 2>/dev/null || true
fi

# --- Madium -----------------------------------------------------------------
if [ ! -f "$MADIUM_EXE" ]; then
    log "starting the Madium installer. Choose Express installation in its window."
    "$WINE" "$INSTALLER" >/dev/null 2>&1 &
    INSTALLER_PID=$!
    for _ in $(seq 1 120); do
        [ -f "$MADIUM_EXE" ] && break
        sleep 5
    done
    [ -f "$MADIUM_EXE" ] || die "Madium.exe never appeared. Finish the installer window, then re-run this script."
    log "Madium installed, waiting for the installer to finish"
    for _ in $(seq 1 60); do
        STATE="$MADIUM_DIR/Installer/install-state.json"
        if [ -f "$STATE" ] && grep -q '"installationComplete": true' "$STATE"; then
            break
        fi
        sleep 5
    done
    wait "$INSTALLER_PID" 2>/dev/null || true
else
    log "Madium already installed at $MADIUM_EXE"
fi

# --- bridge -----------------------------------------------------------------
log "installing the TLS bridge"
cp "$SRC/bridge/proxy.py" "$SRC/bridge/patch_madium.py" \
   "$SRC/bridge/srv.pem" "$SRC/bridge/srv.key" "$BRIDGE_DIR/"
"$WINE" reg import "$SRC/bridge/ca-hklm.reg" >/dev/null 2>&1 || true
"$WINE" reg import "$SRC/bridge/ca-hkcu.reg" >/dev/null 2>&1 || true

python3 "$BRIDGE_DIR/patch_madium.py" "$MADIUM_EXE"

# --- launcher -------------------------------------------------------------
LAUNCHER="$HOME/.local/bin/madux"
mkdir -p "$(dirname "$LAUNCHER")"
cat > "$LAUNCHER" <<LAUNCH
#!/bin/sh
export WINEPREFIX="$PREFIX"
export WINEARCH=win64
export MADUX_BRIDGE="$BRIDGE_DIR"
PROTON="$PROTON"
if [ -x "\$PROTON/files/bin/wine" ]; then
    export LD_LIBRARY_PATH="\$PROTON/files/lib/x86_64-linux-gnu:\$PROTON/files/lib/i386-linux-gnu\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
    WINE="\$PROTON/files/bin/wine"
else
    WINE="$WINE"
fi
if ! ss -ltn 2>/dev/null | grep -q '127.0.0.1:8443'; then
    nohup python3 "\$MADUX_BRIDGE/proxy.py" >/dev/null 2>&1 &
    sleep 1
fi
python3 "\$MADUX_BRIDGE/patch_madium.py" "$MADIUM_EXE" >/dev/null 2>&1 || true
exec "\$WINE" "$MADIUM_EXE" "\$@"
LAUNCH
chmod +x "$LAUNCHER"

DESKTOP="$HOME/.local/share/applications/madux.desktop"
mkdir -p "$(dirname "$DESKTOP")" "$HOME/.local/share/icons"
ICON="$HOME/.local/share/icons/madux.png"
if [ -f "$SRC/madium-favicon.png" ]; then
    cp "$SRC/madium-favicon.png" "$ICON"
fi
cat > "$DESKTOP" <<DESK
[Desktop Entry]
Type=Application
Name=Madux
Comment=Madium Roblox executor
Exec=$LAUNCHER
Categories=Game;
Terminal=false
StartupWMClass=madium
DESK
command -v update-desktop-database >/dev/null && update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true

log "done"
log "launch: $LAUNCHER   (or the Madux menu entry)"
log "first run: open Madux, log in, then install/launch Roblox from inside Madium"
log "updates: Madium can update itself; the launcher re-applies the Wine fixes on every start"
