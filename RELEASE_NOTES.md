# 🎉 Windows release + SNI Spoofing

The BPB core has been refactored several times to provide a fully consistent experience across all platforms, and this release is the result. Only `x64` and `arm64` architectures are supported.  
Note that the Windows app waits for the TUN interface to come up before connecting, to prevent leaks. This takes a few seconds and is not a performance issue.  
The Windows app has three modes: `VPN mode`, `Proxy mode`, and `Set system proxy`. VPN mode requires administrator privileges: either run the app as administrator, or let it restart itself in admin mode when needed.  
Added SNI Spoof for VLESS on Windows x64, with 5 spoof methods and optional fragmentation. It requires administrator rights and currently works only in `Proxy` and `Set system proxy` modes. First two methods are recommended for Iran.

> [!IMPORTANT]
> You should close any Xray or v2ray clients (also from system tray) before connecting, to avoid port conflicts.

## 💡 Bug fixes and improvements

- Made Chain Proxy MUX optional: Xray-core has removed global MUX and now only VLESS and VMess support it on TCP, WS and HTTPUpgrade transport. #20
- Updated domain fronting config and Psiphon combination, fixed leaks and routing.
- Fixed domain fronting ping bug.
- Updated worker script to reduce races, errors etc. This worker update is optional but recommended.
- Some other bug fixes and improvements.
- Added MarkDown renderer for better release notes readability.
- Updated UI components, country flags.
- Refactored BPB core, added API and delegated running other cores and logs as a controller.
- Released Windows builds + 5 methods for SNI spoofing.
- Updated scanner behaviour while pausing, stopping etc.
- Updated logs page and removed caps.
- Fixed DNS tester bug.
- Improved Anti sanction rules performance.
- Separated WARP and MASQUE scanner CIDRs.
- Added optional battery optimization to Android app.
- Added 3rd-party licenses for WinTun, WinDivert, sing-box etc.
- Updated Psiphon tunnel core to v2.0.44.
- Updated Tor expert bundle to v4.9.18.
- Updated Xray core to v26.12.22.

**Full Changelog**: https://github.com/bia-pain-bache/BPB-VPN/compare/v1.3.2...v1.4.1

<table>
  <thead>
    <tr><th>OS</th><th>Download</th></tr>
  </thead>
  <tbody>
    <tr>
      <td rowspan="4">Android</td>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-android-universal.apk"><img alt="APK Universal" src="https://img.shields.io/badge/APK-Universal-green?logo=android"></a></td>
    </tr>
    <tr>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-android-arm64-v8a.apk"><img alt="APK ARM64" src="https://img.shields.io/badge/APK-arm64--v8a-green?logo=android"></a></td>
    </tr>
    <tr>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-android-armeabi-v7a.apk"><img alt="APK ARMv7" src="https://img.shields.io/badge/APK-armeabi--v7a-green?logo=android"></a></td>
    </tr>
    <tr>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-android-x86_64.apk"><img alt="APK x86_64" src="https://img.shields.io/badge/APK-x86__64-green?logo=android"></a></td>
    </tr>
    <tr>
      <td rowspan="2">Windows</td>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-windows-x64.zip"><img alt="x64" src="https://img.shields.io/badge/Portable%20ZIP-x64-blue?logo=windows"></a></td>
    </tr>
    <tr>
      <td><a href="https://github.com/bia-pain-bache/BPB-VPN/releases/download/v1.4.1/bpb-1.4.1-windows-arm64.zip"><img alt="arm64" src="https://img.shields.io/badge/Portable%20ZIP-arm64-blue?logo=windows"></a></td>
    </tr>
  </tbody>
</table>

![GitHub Downloads (all assets, specific tag)](https://img.shields.io/github/downloads/bia-pain-bache/BPB-VPN/v1.4.1/total)
