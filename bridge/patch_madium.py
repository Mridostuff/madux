#!/usr/bin/env python3
"""Re-apply the Wine fixes to Madium.exe after every update.

Madium updates replace Bin/Madium.exe, which throws away three things:

  1. the server URL is pointed at the local TLS bridge (the server's
     certificate has an empty subject, which Wine's verifier rejects)
  2. --no-sandbox is passed to WebView2 (the sandbox does not work under Wine)
  3. --remote-debugging-port=9222 is passed to WebView2 (useful for CDP)

The replacements are same-length byte swaps, so the PE layout stays intact.
Running it twice is a no-op.

Usage: patch_madium.py /path/to/Madium.exe
"""
import shutil
import sys
from pathlib import Path

SWAPS = [
    (b"165.245.199.89", b"127.0.0.1:8443"),
    (b"--autoplay-policy=no-user-gesture-required",
     b"--remote-debugging-port=9222"),
    (b"--disable-features=msWebOOUI,msPdfOOUI,msSmartScreenProtection",
     b"--no-sandbox"),
]


def pad(old, new):
    return new + b" " * (len(old) - len(new))


def main(path):
    exe = Path(path)
    if not exe.is_file():
        print(f"patch: {exe} not found")
        return 1
    data = exe.read_bytes()
    patched = bytearray(data)
    changes = []
    for old, new in SWAPS:
        count = data.count(old)
        if count:
            patched = patched.replace(old, pad(old, new))
            changes.append(f"{count}x {new.decode(errors='replace')}")
    if not changes:
        print("patch: already up to date")
        return 0
    backup = exe.with_suffix(exe.suffix + ".orig")
    if not backup.exists():
        shutil.copy2(exe, backup)
    exe.write_bytes(patched)
    print("patch: applied " + ", ".join(changes))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
