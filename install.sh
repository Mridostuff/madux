#!/usr/bin/env bash
# Madux installer: Madium (Windows) on Linux under Wine, with the local HTTP
# bridge that Madium's server certificate needs and a launcher that re-patches
# the app after every Madium update.
#
# Usage:
#   ./install.sh                 # installs what is missing, no questions
#   ./install.sh --check         # checks what you have and asks before installing/updating
#   ./install.sh --restart       # install, then kill a running Madium and start Madux
#   ./install.sh /path/to/Installer-1.1.2.exe
#
# Optional environment:
#   MADUX_HOME    install root        (default ~/.local/share/madux)
#   MADUX_PREFIX  wine prefix         (default $MADUX_HOME/prefix)
#   MADUX_PROTON  Proton GE tree     (default $MADUX_HOME/proton/GE-Proton11-19-x86_64)
#   MADUX_WINE    wine binary        (default $MADUX_PROTON/files/bin/wine, else wine)
#   MADUX_YES     set to 1 to answer yes to every prompt (unattended installs)
#   MADUX_WEBVIEW2_DIR           existing WebView2 runtime to pin for the
#                                launcher (the fix for a black app window)
#   MADUX_WEBVIEW2_KNOWN_GOOD    newest WebView2 verified under Wine
#   MADUX_WEBVIEW2_MIN_SUPPORTED oldest WebView2 we accept without asking
#   MADUX_EDGECORE_VERSION      Edge core bundle version (default 159.0.4402.72)
#
# Dependencies (WebView2, .NET, VC++) are checked first and only installed
# when missing. Running it again is safe: it completes or fixes an install.
set -euo pipefail

MODE="install"
INSTALLER=""
for arg in "$@"; do
    case "$arg" in
        --check) MODE="check" ;;
        --restart) MODE="restart" ;;
        --yes|-y) MADUX_YES=1 ;;
        --help|-h) MODE="help" ;;
        *) INSTALLER="$arg" ;;
    esac
done
if [ "$MODE" = "help" ]; then
    cat <<'USAGE'
Madux installer
  install.sh              install what is missing (no questions)
  install.sh --check      check what you have and ask before installing/updating
  install.sh --restart    install, then restart Madux
  install.sh /path/to/Installer.exe   use a local Madium installer
Environment: MADUX_HOME MADUX_PREFIX MADUX_PROTON MADUX_WINE MADUX_YES
             MADUX_WEBVIEW2_DIR MADUX_WEBVIEW2_KNOWN_GOOD MADUX_WEBVIEW2_MIN_SUPPORTED
USAGE
    exit 0
fi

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

log() { printf '[madux] %s\n' "$*"; }
die() { printf '[madux] error: %s\n' "$*" >&2; exit 1; }

for tool in python3 curl unzip tar; do
    command -v "$tool" >/dev/null || die "missing required tool: $tool"
done

mkdir -p "$MADUX_HOME" "$CACHE" "$BRIDGE_DIR"

# >>> helpers
ask() { # "question" [default] -> exit 0 for yes. Reads the terminal, not
    # stdin, so prompts still work when this script is piped into bash.
    local question="$1" default="${2:-n}" answer=""
    if [ "${MADUX_YES:-0}" = "1" ]; then
        return 0
    fi
    if { true </dev/tty; } 2>/dev/null; then
        printf '[madux] %s ' "$question" >/dev/tty
        read -r answer </dev/tty || true
    else
        printf '[madux] %s (no terminal, assuming %s)\n' "$question" "$default"
    fi
    case "${answer:-$default}" in
        [yY]*) return 0 ;;
    esac
    return 1
}

version_lt() { # a b -> true when a is older than b
    [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$2" ]
}

newest_version() { # dir [grep pattern]
    [ -d "$1" ] || return 0
    ls -1 "$1" 2>/dev/null | grep -E "${2:-^[0-9]+(\.[0-9]+)+$}" | sort -V | tail -n1 || true
}

require_space() { # needed_kb what
    local free
    free="$(df -Pk "$MADUX_HOME" 2>/dev/null | awk 'NR==2 { print $4 }')" || free=""
    [ -n "${free:-}" ] || return 0
    if [ "$free" -lt "$1" ]; then
        die "not enough disk space in $MADUX_HOME: $(awk -v k="$free" 'BEGIN { printf "%.1f", k / 1048576 }') GB free, $2 needs about $(( $1 / 1024 / 1024 )) GB. Free some space and re-run."
    fi
}

# Newest WebView2 that is known to render under Wine. Newer ones are known to
# show a black window.
WEBVIEW2_KNOWN_GOOD="${MADUX_WEBVIEW2_KNOWN_GOOD:-147.0.3912.98}"
# Oldest WebView2 still supported by Microsoft; below it we offer an update.
WEBVIEW2_MIN_SUPPORTED="${MADUX_WEBVIEW2_MIN_SUPPORTED:-109.0.1518.0}"
WEBVIEW2_ROOT="$PREFIX/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application"
DOTNET_ROOT="$PREFIX/drive_c/Program Files/dotnet/shared/Microsoft.WindowsDesktop.App"

webview2_version() { newest_version "$WEBVIEW2_ROOT"; }
dotnet_version() { newest_version "$DOTNET_ROOT"; }

net48_release() {
    local raw
    raw="$("$WINE" reg query 'HKLM\Software\Microsoft\NET Framework Setup\NDP\v4\Full' /v Release 2>/dev/null \
        | tr -d '\r' | awk '/Release/ { print $NF; exit }')" || raw=""
    case "$raw" in
        0x*|0X*) printf '%d\n' "$raw" 2>/dev/null || true ;;
        *) printf '%s\n' "$raw" ;;
    esac
}

vc_installed() { # both runtimes, as registered by the redist installers
    local x64 x86
    x64="$("$WINE" reg query 'HKLM\Software\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' /v Installed 2>/dev/null \
        | tr -d '\r' | awk '/Installed/ { print $NF; exit }')" || x64=""
    x86="$("$WINE" reg query 'HKLM\Software\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\X86' /v Installed 2>/dev/null \
        | tr -d '\r' | awk '/Installed/ { print $NF; exit }')" || x86=""
    case "$x64" in 0x1|1) ;; *) return 1 ;; esac
    case "$x86" in 0x1|1) ;; *) return 1 ;; esac
}

fetch() { # url dest - an empty file counts as missing (a failed download)
    [ -s "$2" ] || curl -fsSL --retry 3 -o "$2" "$1"
}

port_open() {
    python3 - "$1" <<'PY' >/dev/null 2>&1
import socket, sys
try:
    socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1).close()
except OSError:
    sys.exit(1)
PY
}

start_bridge() {
    if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -q '127.0.0.1:18443'; then
        local line pid
        line="$(ss -ltnp 2>/dev/null | grep '127.0.0.1:18443' | head -n1)"
        pid="$(printf '%s\n' "$line" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
        if [ -n "$pid" ] && ! tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qF "$BRIDGE_DIR/proxy.py"; then
            kill "$pid" 2>/dev/null || true
            sleep 1
        fi
    fi
    port_open 18443 && return 0
    nohup python3 "$BRIDGE_DIR/proxy.py" >>"$MADUX_HOME/bridge.log" 2>&1 &
    for _ in $(seq 1 30); do
        port_open 18443 && return 0
        sleep 0.2
    done
    log "warning: bridge did not start; see $MADUX_HOME/bridge.log"
    return 1
}

stop_wine() {
    local ws
    ws="$(dirname "$WINE")/wineserver"
    if [ -x "$ws" ]; then
        "$ws" -k >/dev/null 2>&1 || true
    elif command -v wineserver >/dev/null; then
        wineserver -k >/dev/null 2>&1 || true
    fi
}

fetch_proton() { # download the newest GE-Proton11 release next to $PROTON
    local url extracted
    require_space $((4 * 1024 * 1024)) "GE-Proton"
    url="$(curl -fsSL -m 30 https://api.github.com/repos/GloriousEggroll/proton-ge-custom/releases 2>/dev/null \
        | python3 -c '
import json, sys
for release in json.load(sys.stdin):
    if not release.get("tag_name", "").startswith("GE-Proton11"):
        continue
    assets = [a for a in release.get("assets", []) if a.get("name", "").endswith(".tar.gz")]
    # x86_64 host: never take the aarch64/arm64 build.
    usable = [a for a in assets
              if not any(w in a["name"].lower() for w in ("aarch64", "arm64"))]
    preferred = [a for a in usable if "x86_64" in a["name"]] or usable
    if preferred:
        print(preferred[0]["browser_download_url"])
        raise SystemExit
' 2>/dev/null)" || url=""
    [ -n "$url" ] || { log "no GE-Proton11 download found"; return 1; }
    log "downloading $url"
    curl -fL --retry 3 -o "$CACHE/proton.tar.gz" "$url" || return 1
    mkdir -p "$(dirname "$PROTON")"
    tar -xzf "$CACHE/proton.tar.gz" -C "$(dirname "$PROTON")" || return 1
    if [ ! -x "$PROTON/files/bin/wine" ]; then
        extracted="$(find "$(dirname "$PROTON")" -maxdepth 1 -type d -name 'GE-Proton11*' \
            ! -name '*aarch64*' ! -name '*arm64*' | sort -V | tail -n1)"
        [ -n "$extracted" ] && PROTON="$extracted"
    fi
    [ -x "$PROTON/files/bin/wine" ] || return 1
    if [ ! -f "$PROTON/files/share/wine/nls/locale.nls" ]; then
        log "GE-Proton extraction is incomplete (out of disk space?) - free space and re-run"
        return 1
    fi
}
# <<< helpers

if [ "$MODE" != "check" ]; then
    require_space $((6 * 1024 * 1024)) "the install"
fi

# Prefer GE-Proton's Wine: plain Wine is what breaks WebView2 rendering.
if [ -n "${MADUX_WINE:-}" ]; then
    WINE="$MADUX_WINE"
elif [ -x "$PROTON/files/bin/wine" ]; then
    WINE="$PROTON/files/bin/wine"
else
    WINE="$(command -v wine || true)"
    if [ -n "$WINE" ]; then
        log "warning: no GE-Proton at $PROTON, using system wine: $WINE"
        log "warning: plain Wine often renders the app window black"
    fi
    if [ -z "${MADUX_PROTON:-}" ] && [ "$MODE" = "check" ] \
        && ask "GE-Proton: not found. Download it (~500 MB)? [y/N]" n; then
        fetch_proton || die "couldn't download GE-Proton"
        WINE="$PROTON/files/bin/wine"
    elif [ -z "${MADUX_PROTON:-}" ] && [ "${MADUX_NO_PROTON:-0}" != "1" ]; then
        log "no GE-Proton found, downloading it (MADUX_NO_PROTON=1 uses system wine)"
        fetch_proton || die "couldn't download GE-Proton"
        WINE="$PROTON/files/bin/wine"
    fi
    [ -n "$WINE" ] || die "no wine found. Install wine, or set MADUX_PROTON to a Proton GE tree"
fi
if [ -n "$WINE" ]; then
    log "using wine: $WINE"
else
    log "wine: none found"
fi

export WINEPREFIX="$PREFIX"
export WINEARCH=win64
if [ -x "$PROTON/files/bin/wine" ]; then
    export LD_LIBRARY_PATH="$PROTON/files/lib/x86_64-linux-gnu:$PROTON/files/lib/i386-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

wine_works() { [ -n "${WINE:-}" ] && "$WINE" --version >/dev/null 2>&1; }
wine_works || die "wine cannot run on this system: $WINE (wrong architecture or missing libraries?)"

# Madium installs under whichever Windows user the prefix has; prefer the
# one that actually contains the executable.
madium_dir() {
    local dir
    for dir in "$PREFIX"/drive_c/users/*/AppData/Local/Madium; do
        if [ -f "$dir/Bin/Madium.exe" ]; then printf '%s\n' "$dir"; return 0; fi
    done
    for dir in "$PREFIX"/drive_c/users/*/AppData/Local/Madium; do
        if [ -d "$dir" ]; then printf '%s\n' "$dir"; return 0; fi
    done
    printf '%s\n' "$PREFIX/drive_c/users/${USER}/AppData/Local/Madium"
}
MADIUM_DIR="$(madium_dir)"
MADIUM_EXE="$MADIUM_DIR/Bin/Madium.exe"

# --- status -----------------------------------------------------------------
# Prints what is installed. Returns 0 when nothing is missing.
status_report() {
    ISSUES=()
    if [ -z "${WINE:-}" ]; then
        log "wine: not found"
        ISSUES+=("wine")
    elif wine_works; then
        log "wine: $WINE"
    else
        log "wine: $WINE (cannot run)"
        ISSUES+=("a working wine")
    fi
    if [ -d "$PREFIX/drive_c" ]; then
        log "prefix: $PREFIX"
    else
        log "prefix: not created yet"
        ISSUES+=("prefix")
    fi
    if [ -f "$MADIUM_EXE" ]; then
        log "Madium: installed"
    else
        log "Madium: not installed"
        ISSUES+=("Madium")
    fi
    WV2_VER="$(webview2_version)"
    if [ -z "$WV2_VER" ]; then
        log "WebView2: not installed"
        ISSUES+=("WebView2")
    elif version_lt "$WV2_VER" "$WEBVIEW2_MIN_SUPPORTED"; then
        log "WebView2: $WV2_VER (old/unsupported)"
        ISSUES+=("WebView2 update")
    elif version_lt "$WEBVIEW2_KNOWN_GOOD" "$WV2_VER"; then
        log "WebView2: $WV2_VER (newer than known-good $WEBVIEW2_KNOWN_GOOD, can render black)"
    else
        log "WebView2: $WV2_VER"
    fi
    if [ -f "$MADUX_HOME/webview2-dir" ]; then
        log "WebView2 pin: $(cat "$MADUX_HOME/webview2-dir")"
    fi
    DOTNET_VER="$(dotnet_version)"
    if [ -n "$DOTNET_VER" ]; then
        log ".NET desktop: $DOTNET_VER"
    else
        log ".NET desktop: not installed"
        ISSUES+=(".NET 8 desktop")
    fi
    if [ -d "$PREFIX/drive_c" ] && wine_works; then
        NET48_VER="$(net48_release || true)"
        if [ -n "$NET48_VER" ] && [ "$NET48_VER" -ge 528040 ] 2>/dev/null; then
            log ".NET Framework: 4.8 (release $NET48_VER)"
        else
            log ".NET Framework: 4.8 not installed"
            ISSUES+=(".NET Framework 4.8")
        fi
    fi
    if vc_installed; then
        log "VC++: installed"
    else
        log "VC++: not installed"
        ISSUES+=("VC++")
    fi
    if [ -f "$BRIDGE_DIR/proxy.py" ]; then
        log "bridge: installed"
    else
        log "bridge: not installed"
        ISSUES+=("bridge")
    fi
    if [ -x "$HOME/.local/bin/madux" ]; then
        log "launcher: $HOME/.local/bin/madux"
    else
        log "launcher: not installed"
        ISSUES+=("launcher")
    fi

    [ "${#ISSUES[@]}" -eq 0 ]
}

log "what is installed:"
if status_report; then
    log "everything is installed."
else
    log "missing or needs attention: ${ISSUES[*]:-}"
fi
if [ "$MODE" = "check" ]; then
    log "check mode: it will ask before installing or updating anything"
fi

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

# --- prebuilt environment --------------------------------------------------
# A fresh prefix gets the known-good Madium environment as a bundle: it is the
# only setup that has been verified to render under Wine.
PREFIX_BUNDLE="$CACHE/prefix-bundle.tar.gz"
PREFIX_BUNDLE_VERSION="${MADUX_PREFIX_BUNDLE_VERSION:-1}"
BUNDLE_MARKER="$PREFIX/.madux-bundle"
if [ "${MADUX_NO_PREFIX_BUNDLE:-0}" != "1" ]; then
    if [ -f "$MADIUM_EXE" ] && [ ! -f "$BUNDLE_MARKER" ]; then
        log "the existing install was not built from the known-good environment"
        if ask "Replace it with the known-good environment? (Madium settings and scripts in that prefix are lost) [y/N]" n; then
            rm -rf "$PREFIX"
        fi
    fi
    if [ ! -f "$MADIUM_EXE" ]; then
        log "installing the prebuilt Madium environment"
        if fetch "https://github.com/$REPO_SLUG/releases/download/prefix-$PREFIX_BUNDLE_VERSION/prefix-bundle.tar.gz" "$PREFIX_BUNDLE" \
            && tar -tzf "$PREFIX_BUNDLE" >/dev/null 2>&1; then
            mkdir -p "$PREFIX"
            tar -xzf "$PREFIX_BUNDLE" -C "$PREFIX" || die "could not unpack the prebuilt environment"
            printf '%s\n' "$PREFIX_BUNDLE_VERSION" > "$BUNDLE_MARKER"
        else
            rm -f "$PREFIX_BUNDLE"
            log "prebuilt environment not available, continuing with the normal install"
        fi
    fi
fi

# The bundle may have just created the Madium install - look again.
MADIUM_DIR="$(madium_dir)"
MADIUM_EXE="$MADIUM_DIR/Bin/Madium.exe"

# --- prefix ---------------------------------------------------------------
if [ -f "$PREFIX/system.reg" ] && grep -q '#arch=win32' "$PREFIX/system.reg"; then
    log "warning: the prefix at $PREFIX is 32-bit, Madium is 64-bit and will not run in it"
    if [ "$MODE" = "check" ] && ask "Delete and recreate it as 64-bit? [y/N]" n; then
        rm -rf "$PREFIX"
    fi
fi
# The prebuilt environment is a complete prefix: do not merge it with a
# freshly created one, that combination does not render.
if [ ! -f "$PREFIX/system.reg" ]; then
    if [ ! -d "$PREFIX/drive_c" ]; then
        log "creating prefix at $PREFIX"
    fi
    if ! "$WINE" wineboot -u >/dev/null 2>&1; then
        log "warning: wineboot failed - the wine tree or the prefix may be broken"
    fi
fi
[ -d "$PREFIX/drive_c" ] || die "wine could not create the prefix at $PREFIX"

# --- dependencies ---------------------------------------------------------
# Every dependency is checked first: an installed component is left alone.
VC_X64="$CACHE/vc_redist.x64.exe"
VC_X86="$CACHE/vc_redist.x86.exe"
WEBVIEW="$CACHE/webview2.exe"
DOTNET="$CACHE/dotnet-8.exe"
NET48="$CACHE/net48.exe"

# WebView2
WV2_VER="$(webview2_version)"
NEED=()
if [ -z "$WV2_VER" ]; then
    NEED+=("WebView2")
elif version_lt "$WV2_VER" "$WEBVIEW2_MIN_SUPPORTED"; then
    log "WebView2: $WV2_VER is old/unsupported (minimum $WEBVIEW2_MIN_SUPPORTED)"
    NEED+=("WebView2")
else
    log "WebView2: $WV2_VER already installed"
fi

WV2_VER="$(webview2_version)"
if [ -n "$WV2_VER" ] && version_lt "$WEBVIEW2_KNOWN_GOOD" "$WV2_VER"; then
    log "WebView2: $WV2_VER is newer than the known-good $WEBVIEW2_KNOWN_GOOD."
    log "WebView2: newer runtimes can render the app window black under Wine."
    log "WebView2: if it does, point MADUX_WEBVIEW2_DIR at an older runtime and re-run."
fi

# Optional pin used by the launcher (fixes a black window).
WV2_PIN="${MADUX_WEBVIEW2_DIR:-}"
if [ -z "$WV2_PIN" ] && [ -f "$MADUX_HOME/webview2-dir" ]; then
    WV2_PIN="$(cat "$MADUX_HOME/webview2-dir")"
fi
if [ -n "$WV2_PIN" ]; then
    if [ -d "$WV2_PIN" ] && [ -f "$WV2_PIN/msedgewebview2.exe" ]; then
        printf '%s\n' "$WV2_PIN" > "$MADUX_HOME/webview2-dir"
        log "WebView2: launcher will pin $WV2_PIN"
    else
        log "WebView2: ignoring $WV2_PIN (not a WebView2 runtime)"
    fi
fi

# Look for a known-good runtime left behind by an older install.
if [ ! -f "$MADUX_HOME/webview2-dir" ]; then
    FOUND_WV2=""
    for candidate in "$HOME/.voltux" "$HOME/.wine" "$HOME/.local/share/madwine"; do
        VER="$(newest_version "$candidate/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application")"
        if [ -n "$VER" ] && ! version_lt "$WEBVIEW2_KNOWN_GOOD" "$VER"; then
            FOUND_WV2="$candidate/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/$VER"
            break
        fi
    done
    if [ -n "$FOUND_WV2" ]; then
        log "WebView2: found a known-good runtime at $FOUND_WV2"
        if [ "$MODE" != "check" ] || ask "Pin it for the launcher (fixes a black window)? [Y/n]" y; then
            printf '%s\n' "$FOUND_WV2" > "$MADUX_HOME/webview2-dir"
            log "WebView2: launcher will pin $FOUND_WV2"
        fi
    fi
fi

# Still no pin and the installed WebView2 is newer than the known-good one:
# download the known-good runtime from the release and pin it.
if [ ! -f "$MADUX_HOME/webview2-dir" ]; then
    WV2_VER="$(webview2_version)"
    if [ -z "$WV2_VER" ] || version_lt "$WEBVIEW2_KNOWN_GOOD" "$WV2_VER"; then
        FETCH_WV2=0
        if [ "$MODE" != "check" ]; then
            FETCH_WV2=1
        elif ask "Download the known-good WebView2 $WEBVIEW2_KNOWN_GOOD (~300 MB)? [Y/n]" y; then
            FETCH_WV2=1
        fi
        if [ "$FETCH_WV2" = 1 ]; then
            ARCHIVE="$CACHE/webview2-$WEBVIEW2_KNOWN_GOOD.tar.gz"
            if fetch "https://github.com/$REPO_SLUG/releases/download/webview2-$WEBVIEW2_KNOWN_GOOD/webview2-$WEBVIEW2_KNOWN_GOOD.tar.gz" "$ARCHIVE" \
                && tar -tzf "$ARCHIVE" >/dev/null 2>&1; then
                mkdir -p "$MADUX_HOME/webview2"
                tar -xzf "$ARCHIVE" -C "$MADUX_HOME/webview2" || true
                if [ -f "$MADUX_HOME/webview2/$WEBVIEW2_KNOWN_GOOD/msedgewebview2.exe" ]; then
                    printf '%s\n' "$MADUX_HOME/webview2/$WEBVIEW2_KNOWN_GOOD" > "$MADUX_HOME/webview2-dir"
                    log "WebView2: pinned the known-good $WEBVIEW2_KNOWN_GOOD"
                else
                    log "WebView2: could not unpack the known-good runtime"
                fi
            else
                rm -f "$ARCHIVE"
                log "WebView2: known-good runtime download failed"
            fi
        fi
    fi
fi

# --- Edge core ------------------------------------------------------------
# Madium's embedded browser only renders when the full Edge core is there.
# The WebView2 runtime alone is not enough under Wine (white window).
EDGECORE_VERSION="${MADUX_EDGECORE_VERSION:-159.0.4402.72}"
EDGECORE_ROOT="$PREFIX/drive_c/Program Files (x86)/Microsoft/EdgeCore"
EDGECORE_ARCHIVE="$CACHE/edgecore-$EDGECORE_VERSION.tar.gz"
if [ -n "$(newest_version "$EDGECORE_ROOT")" ]; then
    log "Edge core: $(newest_version "$EDGECORE_ROOT") already installed"
else
    log "Edge core: installing $EDGECORE_VERSION"
    if fetch "https://github.com/$REPO_SLUG/releases/download/edgecore-$EDGECORE_VERSION/edgecore-$EDGECORE_VERSION.tar.gz" "$EDGECORE_ARCHIVE" \
        && tar -tzf "$EDGECORE_ARCHIVE" >/dev/null 2>&1; then
        mkdir -p "$PREFIX/drive_c/Program Files (x86)/Microsoft"
        tar -xzf "$EDGECORE_ARCHIVE" -C "$PREFIX/drive_c/Program Files (x86)/Microsoft" || true
    else
        rm -f "$EDGECORE_ARCHIVE"
        log "Edge core: download failed, try again later"
    fi
    [ -n "$(newest_version "$EDGECORE_ROOT")" ] || log "Edge core: could not unpack it"
fi

# .NET desktop runtime
DOTNET_VER="$(dotnet_version)"
if [ -n "$DOTNET_VER" ]; then
    log ".NET desktop runtime: $DOTNET_VER already installed"
else
    NEED+=(".NET 8 desktop")
fi

# .NET Framework 4.8
NET48_VER="$(net48_release || true)"
if [ -n "$NET48_VER" ] && [ "$NET48_VER" -ge 528040 ] 2>/dev/null; then
    log ".NET Framework: 4.8 already installed (release $NET48_VER)"
else
    NEED+=(".NET Framework 4.8")
fi

# VC++ x64/x86
if vc_installed; then
    log "VC++ runtime: already installed"
else
    NEED+=("VC++ x64/x86")
fi

install_dep() { # item
    case "$1" in
        WebView2)
            fetch "https://go.microsoft.com/fwlink/p/?LinkId=2124703" "$WEBVIEW"
            "$WINE" "$WEBVIEW" /silent /install >/dev/null 2>&1 || true
            ;;
        ".NET 8 desktop")
            fetch "https://aka.ms/dotnet/8.0/windowsdesktop-runtime-win-x64.exe" "$DOTNET"
            "$WINE" "$DOTNET" /install /quiet /norestart >/dev/null 2>&1 || true
            ;;
        ".NET Framework 4.8")
            fetch "https://go.microsoft.com/fwlink/?linkid=2088631" "$NET48"
            "$WINE" "$NET48" /q /norestart >/dev/null 2>&1 || true
            ;;
        "VC++ x64/x86")
            fetch "https://aka.ms/vc14/vc_redist.x64.exe" "$VC_X64"
            fetch "https://aka.ms/vc14/vc_redist.x86.exe" "$VC_X86"
            "$WINE" "$VC_X64" /install /quiet /norestart >/dev/null 2>&1 || true
            "$WINE" "$VC_X86" /install /quiet /norestart >/dev/null 2>&1 || true
            ;;
    esac
}

if [ "${#NEED[@]}" -eq 0 ]; then
    log "dependencies: everything already installed"
elif [ "$MODE" != "check" ]; then
    log "installing: ${NEED[*]}"
    for item in "${NEED[@]}"; do
        install_dep "$item"
    done
else
    for item in "${NEED[@]}"; do
        case "$item" in
            WebView2) question="WebView2: install/update it now? [Y/n]" ;;
            ".NET 8 desktop") question=".NET 8 desktop runtime: not installed. Install it? [Y/n]" ;;
            ".NET Framework 4.8") question=".NET Framework 4.8: not installed. Install it? [Y/n]" ;;
            "VC++ x64/x86") question="VC++ x64/x86 runtime: not installed. Install it? [Y/n]" ;;
        esac
        if ask "$question" y; then
            install_dep "$item"
        fi
    done
fi

# Roblox's Direct3D path needs the vkd3d DLLs that Proton ships.
if [ -d "$PROTON/files/lib/vkd3d/x86_64-windows" ]; then
    cp "$PROTON/files/lib/vkd3d/x86_64-windows/"*.dll "$PREFIX/drive_c/windows/system32/" 2>/dev/null || true
    cp "$PROTON/files/lib/vkd3d/i386-windows/"*.dll "$PREFIX/drive_c/windows/syswow64/" 2>/dev/null || true
fi

# --- bridge -----------------------------------------------------------------
# Install and start the bridge before Madium can be launched by its installer,
# so the very first setup screen can reach the server.
log "installing the local bridge"
cp "$SRC/bridge/proxy.py" "$SRC/bridge/patch_madium.py" "$BRIDGE_DIR/"
start_bridge || true

# --- Madium -----------------------------------------------------------------
INSTALL_MADIUM=0
if [ -f "$MADIUM_EXE" ]; then
    log "Madium already installed at $MADIUM_EXE"
    if [ "$MODE" = "check" ] && ask "Reinstall Madium? [y/N]" n; then
        INSTALL_MADIUM=1
    fi
elif [ "$MODE" != "check" ] || ask "Madium is not installed. Install Madux now? [Y/n]" y; then
    INSTALL_MADIUM=1
fi

if [ "$INSTALL_MADIUM" = 1 ]; then
    log "starting the Madium installer. Choose Express installation in its window."
    "$WINE" "$INSTALLER" >/dev/null 2>&1 &
    INSTALLER_PID=$!
    for _ in $(seq 1 120); do
        MADIUM_DIR="$(madium_dir)"
        MADIUM_EXE="$MADIUM_DIR/Bin/Madium.exe"
        [ -f "$MADIUM_EXE" ] && break
        sleep 5
    done
    [ -f "$MADIUM_EXE" ] || die "Madium.exe never appeared. Finish the installer window, then re-run this script."
    log "Madium installed at $MADIUM_EXE, waiting for the installer to finish"
    for _ in $(seq 1 60); do
        STATE="$MADIUM_DIR/Installer/install-state.json"
        if [ -f "$STATE" ] && grep -q '"installationComplete": true' "$STATE"; then
            break
        fi
        sleep 5
    done
    wait "$INSTALLER_PID" 2>/dev/null || true
fi

# Stop any unpatched instance the Madium installer may have auto-launched,
# then patch the exe on disk before starting Madux.  On a repair run, only
# stop Wine if the exe is actually in use and cannot be patched in place.
if [ "$INSTALL_MADIUM" = 1 ]; then
    stop_wine
    sleep 1
fi
if ! python3 "$BRIDGE_DIR/patch_madium.py" "$MADIUM_EXE"; then
    if [ "$INSTALL_MADIUM" != 1 ]; then
        log "Madium is running; stopping it to patch the exe"
        stop_wine
        sleep 1
        python3 "$BRIDGE_DIR/patch_madium.py" "$MADIUM_EXE" \
            || die "could not patch $MADIUM_EXE"
    else
        die "could not patch $MADIUM_EXE"
    fi
fi

# --- Roblox fallback ------------------------------------------------------
# Newer Roblox builds hang under Wine after the forced update. Pin the last
# build verified to launch (0.751.0.7511602) and make sure Roblox's updater
# executable is absent from that version folder, otherwise Roblox replaces it
# with the latest build before the player window opens.
ROBLOX_PIN_VERSION="${MADUX_ROBLOX_VERSION:-0.751.0.7511602}"
ROBLOX_PIN_GUID="${MADUX_ROBLOX_GUID:-version-c1f9d027352b4852}"
ROBLOX_PIN_SHA256="4364b9ff5d7429ba340d7e2f1f0eabae3bd3f960265fa66914334135e48c1882"
ROBLOX_PIN_ARCHIVE="$CACHE/roblox-patches-$ROBLOX_PIN_VERSION.tar.gz"
if [ "${MADUX_NO_ROBLOX_PIN:-0}" != "1" ]; then
    WINUSER="$(basename "$(dirname "$(dirname "$(dirname "$MADIUM_DIR")")")")"
    ROBLOX_DIR="$PREFIX/drive_c/users/$WINUSER/AppData/Local/Roblox"
    ROBLOX_PIN_DIR="$ROBLOX_DIR/Versions/$ROBLOX_PIN_GUID"
    NEED_PIN=0
    for f in RobloxPlayerBeta.exe RobloxPlayerBeta.dll RobloxPlayerBeta_old.dll Madium.dll cache.bin; do
        [ -f "$ROBLOX_PIN_DIR/$f" ] || NEED_PIN=1
    done
    if [ "$NEED_PIN" = 1 ]; then
        log "Roblox: installing fallback $ROBLOX_PIN_VERSION"
        # Base build comes straight from Roblox's CDN (fast); only the small
        # Madium-patched files are downloaded from the Madux release.
        if [ ! -f "$ROBLOX_PIN_DIR/RobloxPlayerBeta.exe" ]; then
            python3 - "$ROBLOX_PIN_GUID" "$ROBLOX_PIN_DIR" "$CACHE" <<'PY' || log "Roblox: base build download failed"
import hashlib, os, shutil, sys, urllib.request, zipfile
guid, dest, cache = sys.argv[1:4]
cdn = "https://setup-aws.rbxcdn.com"
def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Madux/1.0"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read()
def md5(path):
    h = hashlib.md5()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
zdir = os.path.join(cache, "roblox-" + guid)
os.makedirs(zdir, exist_ok=True)
os.makedirs(dest, exist_ok=True)
manifest = get("%s/%s-rbxPkgManifest.txt" % (cdn, guid)).decode("utf-8").splitlines()
if not manifest or manifest[0].strip() != "v0":
    raise SystemExit("unexpected package manifest")
for i in range(1, len(manifest), 4):
    name, want = manifest[i].strip(), manifest[i + 1].strip()
    if name == "RobloxPlayerInstaller.exe":
        continue
    path = os.path.join(zdir, name)
    if not (os.path.isfile(path) and md5(path) == want):
        with open(path, "wb") as fh:
            fh.write(get("%s/%s-%s" % (cdn, guid, name)))
    if md5(path) != want:
        raise SystemExit("md5 mismatch for " + name)
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            rel = info.filename.replace("\\", "/").lstrip("/")
            if not rel or rel.endswith("/"):
                continue
            out = os.path.normpath(os.path.join(dest, rel))
            if not out.startswith(dest + os.sep):
                raise SystemExit("unsafe path in " + name)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            with z.open(info) as src, open(out, "wb") as dst:
                shutil.copyfileobj(src, dst)
PY
        fi
        PARTS_OK=1
        for i in $(seq 0 11); do
            PART="roblox-patches.part$(printf '%02d' "$i")"
            DEST_PART="$CACHE/$PART"
            if ! fetch "https://github.com/$REPO_SLUG/releases/download/roblox-$ROBLOX_PIN_VERSION/$PART" "$DEST_PART"; then
                rm -f "$DEST_PART"
                PARTS_OK=0
                break
            fi
        done
        if [ "$PARTS_OK" = 1 ]; then
            cat "$CACHE"/roblox-patches.part* > "$ROBLOX_PIN_ARCHIVE"
            SUM="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$ROBLOX_PIN_ARCHIVE")"
            if [ "$SUM" = "$ROBLOX_PIN_SHA256" ]; then
                mkdir -p "$ROBLOX_PIN_DIR"
                if ! tar -xzf "$ROBLOX_PIN_ARCHIVE" -C "$ROBLOX_PIN_DIR"; then
                    log "Roblox: fallback patches did not unpack"
                fi
            else
                rm -f "$ROBLOX_PIN_ARCHIVE" "$CACHE"/roblox-patches.part*
                log "Roblox: fallback patch checksum mismatch"
            fi
        else
            rm -f "$ROBLOX_PIN_ARCHIVE"
            log "Roblox: fallback patch download failed"
        fi
    fi
    if [ -f "$ROBLOX_PIN_DIR/RobloxPlayerBeta.exe" ]; then
        # Roblox skips its forced update when this file is missing.
        if [ -f "$ROBLOX_PIN_DIR/RobloxPlayerInstaller.exe" ]; then
            mv -f "$ROBLOX_PIN_DIR/RobloxPlayerInstaller.exe" \
                "$ROBLOX_PIN_DIR/RobloxPlayerInstaller.exe.disabled" 2>/dev/null || true
        fi
        log "Roblox: pinning $ROBLOX_PIN_VERSION ($ROBLOX_PIN_GUID)"
        SETTINGS="$MADIUM_DIR/Config/settings.json"
        mkdir -p "$(dirname "$SETTINGS")"
        python3 - "$SETTINGS" "$WINUSER" "$ROBLOX_PIN_GUID" "$MADIUM_DIR/Installer/install-state.json" <<'PY'
import json, os, sys
settings, user, guid, state = sys.argv[1:5]
want = "C:\\users\\%s\\AppData\\Local\\Roblox\\Versions\\%s" % (user, guid)
try:
    with open(settings, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    data = {}
data["roblox.install_path"] = want
with open(settings, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
if os.path.isfile(state):
    try:
        with open(state, encoding="utf-8") as fh:
            st = json.load(fh)
        st["robloxVersion"] = guid
        with open(state, "w", encoding="utf-8") as fh:
            json.dump(st, fh, indent=2)
    except Exception:
        pass
PY
    else
        log "warning: Roblox fallback was not installed; Roblox will keep using the current build"
    fi
fi

# --- launcher -------------------------------------------------------------
LAUNCHER="$HOME/.local/bin/madux"
mkdir -p "$(dirname "$LAUNCHER")"
cat > "$LAUNCHER" <<LAUNCH
#!/bin/sh
export WINEPREFIX="$PREFIX"
export WINEARCH=win64
export MADUX_BRIDGE="$BRIDGE_DIR"
MADUX_HOME="$MADUX_HOME"
if [ -f "\$MADUX_HOME/webview2-dir" ]; then
    WV2="\$(cat "\$MADUX_HOME/webview2-dir")"
    if [ -d "\$WV2" ]; then
        export WEBVIEW2_BROWSER_EXECUTABLE_FOLDER="Z:\$(printf '%s' "\$WV2" | tr '/' '\\\\')"
    fi
fi
# WebView2 under Wine draws in software; GPU compositing is what turns the
# window black on many drivers. Override by exporting your own value.
export WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="\${WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS:---disable-gpu}"
PROTON="$PROTON"
if [ -x "\$PROTON/files/bin/wine" ]; then
    export LD_LIBRARY_PATH="\$PROTON/files/lib/x86_64-linux-gnu:\$PROTON/files/lib/i386-linux-gnu\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
    WINE="\$PROTON/files/bin/wine"
else
    WINE="$WINE"
fi
bridge_ready() {
    python3 -c 'import socket; socket.create_connection(("127.0.0.1", 18443), 1).close()' 2>/dev/null
}
if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -q '127.0.0.1:18443'; then
    _line="\$(ss -ltnp 2>/dev/null | grep '127.0.0.1:18443' | head -n1)"
    _pid="\$(printf '%s\n' "\$_line" | sed -n 's/.*pid=\([0-9]*\).*/\1/p')"
    if [ -n "\$_pid" ] && ! tr '\0' ' ' < "/proc/\$_pid/cmdline" 2>/dev/null | grep -qF "\$MADUX_BRIDGE/proxy.py"; then
        kill "\$_pid" 2>/dev/null || true
        sleep 1
    fi
fi
if ! bridge_ready; then
    nohup python3 "\$MADUX_BRIDGE/proxy.py" >>"\$MADUX_BRIDGE/bridge.log" 2>&1 &
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        bridge_ready && break
        sleep 0.2
    done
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

if [ "$MODE" = "restart" ]; then
    pkill -f 'Madium.exe' 2>/dev/null || true
    pkill -f 'Installer-.*\.exe' 2>/dev/null || true
    sleep 1
    if [ -x "$LAUNCHER" ]; then
        nohup "$LAUNCHER" >/dev/null 2>&1 &
        log "restarted Madux"
    fi
elif [ -f "$MADIUM_EXE" ] && [ -x "$LAUNCHER" ]; then
    if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && ask "Open Madux now? [Y/n]" y; then
        nohup "$LAUNCHER" >/dev/null 2>&1 &
        log "opening Madux"
    else
        log "open madux now: $LAUNCHER"
    fi
fi
