# Madux installer

Madium (Windows Roblox executor) on Linux under Wine, packaged so it can be
handed to someone else.

## What it sets up

- A Wine prefix with WebView2 and the VC++ runtimes
- Madium 4.x through its own Windows installer
- A local TLS bridge on `127.0.0.1:8443`: Madium's server certificate has an
  empty subject field, which Wine's verifier rejects. The bridge presents a
  certificate the prefix trusts and forwards to the real server, rewriting
  URLs in both directions, so login / patch / update still hit the real thing.
- A `madux` launcher that re-applies the Wine fixes every time it starts, so a
  Madium self-update does not break the setup.

## Requirements

- Linux x86_64, ~5 GB free disk
- `python3`, `curl`, `unzip`, `tar`
- Wine. Recommended: a Proton GE tree (e.g. GE-Proton11), pointed at with
  `MADUX_PROTON=/path/to/GE-Proton11-19-x86_64`. System Wine usually works too.
- The Madium installer exe (`Installer-*.exe`)

## Install

```bash
./install.sh
```

No exe needed: the script asks the Madium server for the current installer
version and downloads it (checksum-pinned for 1.1.2). You can still pass a
local installer: `./install.sh /path/to/Installer.exe`.

During the installer window choose **Express installation**. The script waits
for it to finish.

Then launch `madux` (or the Madux menu entry), log in, and install/launch
Roblox from inside Madium.

## Notes

- Roblox itself is installed and patched by Madium, not by this script.
- If the Madium installer shows its own dependency screen and it errors, that is
  fine: this script already installed WebView2, .NET 8, .NET 4.8 and the VC++
  runtimes into the prefix before starting it.
- Madium updates replace its exe; the launcher re-patches it on the next
  start automatically.
- The WebView2 UI is the finicky part under Wine. If the window is black,
  the launcher/prefix settings are the place to look.
