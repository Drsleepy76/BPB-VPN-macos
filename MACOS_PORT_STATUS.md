# macOS System Proxy backend (implementation component)

This branch targets Apple Silicon macOS and the **System Proxy** connection mode only.
It does not implement a VPN/Packet Tunnel mode.

`scripts/macos_system_proxy.py` is the macOS counterpart to the existing Windows
`system-proxy.ps1`. It snapshots the active network services' HTTP and HTTPS proxy
settings, points both to the local BPB HTTP proxy, and restores the saved settings.

The helper intentionally does not elevate itself. The application must request
administrator approval through a macOS-supported privileged operation before calling
it, and must invoke `restore` on disconnect and during startup recovery. Do not run
the whole Flutter application as root.

This component alone is not a complete macOS app port. The Flutter macOS runner,
Dart platform adapter, application lifecycle recovery, and a signed/notarized
distribution path still need to be integrated and verified before publishing a DMG.
