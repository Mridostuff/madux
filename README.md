# Madux installer

Madium (a Windows Roblox executor) on Linux under Wine, packaged so it can be
handed to someone else as one command.

## What it sets up

- A Wine prefix with WebView2, .NET 8 desktop runtime, .NET Framework 4.8 and
  the VC++ x86/x64 runtimes (each one is checked first and only installed
  when missing; an old/unsupported WebView2 asks before updating)
- The vkd3d DLLs Roblox's Direct3D path needs
- Madium itself, through Madium's own Windows installer
- A local TLS bridge on `127.0.0.1:8443`
- A `madux` launcher and a desktop entry

## Why there is a bridge

Madium talks to its own server at `https://165.245.199.89`. That server's
certificate has an **empty subject field**. Windows and Chromium accept it,
but the certificate verifier the app uses through Wine rejects it, so every
request fails with a generic "error sending request".

The bridge fixes that without touching the real server:

- it listens on `127.0.0.1:8443` with a certificate the prefix trusts
- it forwards every request to `165.245.199.89:443`
- it rewrites the host header on the way out, and rewrites
  `165.245.199.89` URLs back to the bridge on the way in, so downloads,
  login, patching and updates all still come from the real server

The installer adds the bridge certificate to the prefix's stores, and the
launcher starts the bridge automatically.

## Why the launcher re-patches

Madium updates replace `Bin/Madium.exe`, which throws away three fixes:

1. the server URL pointed at the bridge
2. `--no-sandbox` for WebView2 (the Chromium sandbox does not work under Wine)
3. `--remote-debugging-port=9222` for WebView2 (debugging, optional)

The `madux` launcher re-applies them on every start, so a Madium self-update
does not break the install. Same-length byte swaps, so the PE stays intact,
and a copy of the untouched exe is kept as `Madium.exe.orig` the first time.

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

No exe needed: the script asks the Madium server for the current installer
version and downloads it (checksum-pinned for 1.1.2). A local installer is
still accepted: `./install.sh /path/to/Installer.exe`.

During the installer window choose **Express installation**. The script waits
for it to finish.

The script doubles as a fixer: run it again at any time. It first prints what
is installed, then only installs what is missing, asks before reinstalling
Madium, asks before installing missing dependencies, and offers to open Madux
when it's done.

## Check what is installed

```bash
curl -fsSL https://raw.githubusercontent.com/Mridostuff/madux/main/install.sh | bash -s -- --check
```

Prints the status of wine, the prefix, Madium, WebView2, .NET, VC++, the
bridge and the launcher, and changes nothing. Locally: `./install.sh --check`.

## If the app window is black

That is WebView2 failing to draw under Wine, not Madium itself. The
known-good WebView2 runtime is `147.0.3912.98`; newer ones can render the
window black. If you already have an older runtime, point the installer at it:

```bash
MADUX_WEBVIEW2_DIR=/path/to/EdgeWebView/Application/147.0.3912.98 \
  curl -fsSL https://raw.githubusercontent.com/Mridostuff/madux/main/install.sh | bash
```

The launcher then exports `WEBVIEW2_BROWSER_EXECUTABLE_FOLDER` for that
runtime, and it passes `--disable-gpu` to WebView2 by default (override with
`WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS`). If you have no older runtime to
point at, try the newest one with those flags first, then a fresh prefix or a
different Wine/Proton build.

## After install

1. Launch `madux` (or the Madux menu entry)
2. Log in
3. Install / launch Roblox from inside Madium

## Updating

Nothing to do. Madium can update itself; the next `madux` start re-patches the
new exe. Roblox versions are downloaded and patched by Madium.

## Troubleshooting

- **Black app window**: see
  [If the app window is black](#if-the-app-window-is-black).
- **Server unreachable inside the app**: check the bridge is up
  (`ss -ltn | grep 8443`) and that the exe is patched
  (`python3 bridge/patch_madium.py /path/to/Madium.exe`).
- **Roblox closes before a window**: missing vkd3d DLLs in the prefix, or the
  Roblox build is not the one Madium patched.
- **Installer dependency screen errors**: ignore it, the script already
  installed those runtimes.

## Files

- `install.sh` - the installer
- `bridge/proxy.py` - the TLS bridge
- `bridge/patch_madium.py` - re-applies the exe fixes
- `bridge/*.pem`, `bridge/*.key` - the local bridge certificate
- `bridge/ca-*.reg` - certificate store entries for the prefix
- `madium-favicon.png` - menu icon
