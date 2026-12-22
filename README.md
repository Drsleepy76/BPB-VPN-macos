# BPB VPN

**One app. Multiple ways to stay connected.**

BPB brings highly customizable Cloudflare CDN connections, Psiphon, Tor, SSH and Serverless solutions together in one approachable VPN client powered by [Xray-core](https://xtls.github.io). Start with the guided setup, then choose a ready-to-use connection or fine-tune the details for your network.

> Built for networks where ordinary connections may be restricted. Results depend on your network and configuration; no method can guarantee access everywhere.

## What makes BPB different?

- **Your own Cloudflare setup:** Deploy private Workers and Pages from the app using your own Cloudflare account. The guided wizard walks you through it.
- **More than one route:** Choose VLESS, WARP, MASQUE, SSH or Serverless connections. Psiphon and Tor are also optimized, built in and can be combined with Serverless methods to bypass regular restrictions.
- **Tunable for your network:** Adjust SNI and connection IPs, TLS fingerprints, TCP fragmentation, UDP obfuscation, DNS, routing and more DPI bypassing tricks without being locked into one preset.
- **Find responsive endpoints:** Built-in **REAL** scanners help discover Cloudflare IPs and WARP/MASQUE endpoints. Results depend on your current network and selected settings.
- **Useful everyday controls:** Per-app proxying, proxy-chain imports, connection logs, configuration sharing and customizable theme.

## Get started

1. Download the latest Android APK or Windows portable ZIP from [Releases](https://github.com/bia-pain-bache/BPB-VPN/releases/latest).
2. Open BPB and follow the setup wizard. BPB guides deployment in the app.
3. Choose a connection and connect. Psiphon, Tor and Serverless are available without adding a Cloudflare account.

Use the **universal APK** if you are unsure which download to choose for Android. Release notes and checksums are included with each release.

## Customize when you need to

Most users can begin with the defaults. If a connection needs adjustment, BPB brings the relevant controls together:

- Choose or scan clean IPs, endpoints, Tor bridges, and tune SNI and TLS fingerprint settings.
- Enable TCP fragmentation, UDP obfuscation, ECH connection or SNI Spoof where they help your network.
- Configure traffic splitting (routing), DNS, IPv4/IPv6, or proxy only selected apps.
- Import supported v2ray links or WireGuard configurations as chain proxies.
- Review live connection logs and export or share settings with others.

These are options to experiment with no guarantee. The best settings vary by ISP, location and network conditions.

## Platform

The VPN is only supported on **Android** and **Windows** for now. Other platform builds will be released one by one.

## Open source

BPB is licensed under the [GNU GPL v3.0](LICENSE). See [release notes](RELEASE_NOTES.md) for recent changes and [Issues](https://github.com/bia-pain-bache/BPB-VPN/issues) to report technical bugs or misconfigurations.

## Third-party components

BPB bundles or builds on the following projects, each under its own license:

- [Tor Expert Bundle](https://www.torproject.org/download/tor/) ([BSD 3-Clause](https://gitlab.torproject.org/tpo/core/tor/-/blob/main/LICENSE)) and its bundled pluggable transports
- [Psiphon tunnel core](https://github.com/Psiphon-Labs/psiphon-tunnel-core) ([GNU GPL v3.0](https://github.com/Psiphon-Labs/psiphon-tunnel-core/blob/master/LICENSE))
- [Xray-core](https://github.com/XTLS/Xray-core) ([MPL 2.0](https://github.com/XTLS/Xray-core/blob/main/LICENSE))
- [sing-box](https://github.com/SagerNet/sing-box) ([GNU GPL v3.0 or later](https://github.com/SagerNet/sing-box/blob/v1.14.8/LICENSE)), used for SNI spoofing
- [WinDivert](https://github.com/basil00/WinDivert) ([LGPL v3 or GPL v2](https://github.com/basil00/WinDivert/blob/master/LICENSE)), Windows packet injection
- [Wintun](https://www.wintun.net) (Prebuilt Binaries License), Windows VPN adapter
- [Iran-v2ray-rules](https://github.com/Chocolate4U/Iran-v2ray-rules) ([GNU GPL v3.0](https://github.com/Chocolate4U/Iran-v2ray-rules/blob/HEAD/LICENSE)), routing data
