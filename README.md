# Madux installer

Madium (a Windows Roblox executor) on Linux under Wine, packaged so it can be
handed to someone else as one command.

## What it sets up

- A Wine prefix with WebView2, .NET 8 desktop runtime, .NET Framework 4.8,
  the VC++ x86/x64 runtimes and the Edge core bundle Madium's embedded
  browser needs (each one is checked first and only installed when missing;
  an old/unsupported WebView2 asks before updating)
- On a fresh install, a prebuilt Madium environment is unpacked first: it is
  the only configuration verified to render under Wine
- The vkd3d DLLs Roblox's Direct3D path needs
- Madium itself, through Madium's own Windows installer
- A local HTTP bridge on `127.0.0.1:18443`
- A small Wine compatibility helper for the newest Roblox builds
- Full paths for Wine's core font registry entries (bare file names make
  Madium show a pure white window)
- A `madux` launcher and a desktop entry

## Why there is a bridge

Madium talks to its own server at `https://165.245.199.89`. That server's
certificate has an **empty subject field**. Windows and Chromium accept it,
but the certificate verifier the app uses through Wine rejects it, so every
request fails with a generic "error sending request".

The bridge fixes that without touching the real server:

- it listens on `127.0.0.1:18443` as a plain HTTP server (no certificate or
  certificate-store setup needed in the Wine prefix)
- it forwards every request to `165.245.199.89:443` over verified TLS
- it rewrites the host header on the way out, and rewrites
  `165.245.199.89` URLs back to the bridge on the way in, so downloads,
  login, patching and updates all still come from the real server

The installer starts the bridge before Madium can be launched, and the
launcher starts it automatically if it is not already running.

## Why the launcher re-patches

Madium updates replace `Bin/Madium.exe`, which throws away three fixes:

1. the server URL pointed at the bridge
2. `--no-sandbox` for WebView2 (the Chromium sandbox does not work under Wine)
3. `--remote-debugging-port=9222` for WebView2 (debugging, optional)

The `madux` launcher re-applies them on every start, so a Madium self-update
does not break the install. Same-length byte swaps, so the PE stays intact,
and a copy of the untouched exe is kept as `Madium.exe.orig` the first time.

The installer also stops the unpatched Madium instance that Madium's own
installer may auto-launch, patches the installed exe on disk, and starts the
patched app, so the first setup screen can reach the server. Wine's Windows
profile is detected automatically (`steamuser` with GE-Proton, or `$USER`
with system Wine).

The launcher also makes sure the bridge on `127.0.0.1:18443` is the
Madux bridge: if another process is listening there, it is stopped and the
Madux bridge is started.

## Why there is a Wine compatibility helper

Recent Roblox builds start with a loader (`RobloxPlayerBeta.dll`) that asks
Wine for `ProcessMitigationPolicy` (`NtQueryInformationProcess` information
class 52). Wine does not implement that query, so the loader gives up with
exit code `90` after about 20 seconds and no Roblox window or player log
appears. Older Roblox builds do not make that check.

The installer builds `ntqueryfix.so` (or copies the prebuilt one when there is
no C compiler) into the Madux home directory. The `madux` launcher loads it
with `LD_PRELOAD` for Wine only, so the helper answers just that one query and
leaves the Wine prefix and Roblox files untouched. Roblox launched by Madium
inherits it automatically.

## Why relative Wine fonts show a white window

Wine can create the Fonts keys under `HKLM\Software\Microsoft\Windows NT`
(and its 32-bit/`CurrentVersion` counterparts) with bare file names such as
`arial.ttf` instead of full paths. When Madium reads the system text scale,
Wine's missing font lookup recurses until the stack overflows, and the app
window stays pure white.

On every run, `wine/fix_fonts.py` finds those relative entries and points
them at the real font files shipped with Proton/Wine using absolute `Z:` paths.
Existing installs are repaired by running the same install command again.

## Requirements

- Linux x86_64, ~5 GB free disk
- `python3`, `curl`, `unzip`, `tar`
- Wine. Recommended: a Proton GE tree (e.g. GE-Proton11), selected with
  `MADUX_PROTON=/path/to/GE-Proton11-19-x86_64`. If none is found the script
  offers to download GE-Proton11 (~500 MB) and otherwise falls back to system
  Wine.

Prompts read from the terminal, so they still work with the piped one-liner.
`MADUX_YES=1` answers yes to every prompt for an unattended install.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/Mridostuff/madux/main/install.sh | bash
```

Installs what is missing and leaves what is already there alone - no
questions. Re-running it is safe.

- No exe needed: the script asks the Madium server for the current installer
  version and downloads it (checksum-pinned for 1.1.2). A local installer is
  still accepted: `./install.sh /path/to/Installer.exe`.
- During the installer window choose **Express installation**. The script
  waits for it to finish.

## Check and fix (asks first)

```bash
curl -fsSL https://raw.githubusercontent.com/Mridostuff/madux/main/install.sh | bash -s -- --check
```

Checks the real versions on your system - WebView2, .NET 8 desktop, .NET
Framework 4.8, VC++, GE-Proton and Madium - and asks before installing or
updating each missing or outdated one (and before reinstalling Madium if it is
already installed).

- `MADUX_YES=1` answers yes to every prompt.
- **Black app window**: that is WebView2 failing to draw under Wine, not
  Madium itself. The known-good WebView2 runtime is `147.0.3912.98`; newer
  ones can render the window black. The installer now downloads and pins that
  runtime automatically when the installed one is newer (in `--check` mode it
  asks first), or reuses one found from an older install. You can still force
  one with `MADUX_WEBVIEW2_DIR=/path/to/EdgeWebView/Application/<version>`.
  The launcher passes `--disable-gpu` to WebView2 (override with
  `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS`).

## After install

1. Launch `madux` (or the Madux menu entry)
2. Log in
3. Install / launch Roblox from inside Madium

## Updating

Nothing to do. Madium can update itself; the next `madux` start re-patches the
new exe. Roblox versions are downloaded and patched by Madium. To repair an
existing install, run the same install command again.

## Troubleshooting

- **Black or white app window right after launch**: wait 40-80 seconds
  first, the embedded browser is slow to paint on the first start. If it
  stays pure white, Wine's relative font registry entries are the cause;
  re-run the install command to repair them. For a black window see the
  notes under [Install](#install).
- **Server unreachable inside the app**: check the bridge is up
  (`ss -ltn | grep 18443`) and that the exe is patched
  (`python3 bridge/patch_madium.py /path/to/Madium.exe`). If Madium is still
  showing the setup screen, close it and launch Madux again so the patched
  exe and bridge are used.
- **Roblox closes before a window**: missing vkd3d DLLs in the prefix, or the
  Roblox build is not the one Madium patched.
- **Newest Roblox exits with code 90 after ~20 seconds**: the Wine
  compatibility helper was not installed or not loaded. Re-run the install
  command, then start Madium through `madux` so Roblox inherits the helper.
  Check that `~/.local/share/madux/ntqueryfix.so` exists.
- **Installer dependency screen** (`Madium needs a few things first`, e.g.
  `vc86`): click **Download**. It usually wants the 32-bit VC++ runtime; the
  script installs both the 64-bit and 32-bit ones when either is missing.

## Files

- `install.sh` - the installer
- `bridge/proxy.py` - the local HTTP bridge
- `bridge/patch_madium.py` - re-applies the exe fixes
- `wine/ntqueryfix.c` - source for the newest-Roblox Wine compatibility helper
- `wine/ntqueryfix.so` - prebuilt copy used when no C compiler is installed
- `wine/fix_fonts.py` - repairs relative Wine font registry entries
- `bridge/*.pem`, `bridge/*.key`, `bridge/ca-*.reg` - old TLS bridge files,
  no longer used by the installer
- `madium-favicon.png` - menu icon
