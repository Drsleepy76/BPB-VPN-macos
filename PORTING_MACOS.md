# BPB on macOS (Apple Silicon) — porting notes

Status: **first milestone**. Proxy mode and Set system proxy mode work through
the same Go core as Windows; VPN (TUN) mode is not wired up on macOS yet and
is hidden/gated in the UI instead of half-starting. The app is built on
GitHub Actions and delivered as an ad-hoc-signed `.dmg` — **no local Xcode
install is needed to run it** (Command Line Tools alone are enough for the
few Terminal commands below; even those are optional).

## Install (M1 Mac, no Xcode needed)

1. On GitHub, open the fork's **Actions** tab → **macOS** workflow → latest
   successful run → download the **macos-arm64-dist** artifact.
2. Unzip it and open `bpb-<version>-macos-arm64.dmg`.
3. Drag **BPB.app** onto the **Applications** shortcut in the DMG window.
4. First launch: right-click (Control-click) **BPB** in Applications →
   **Open** → **Open** again in the dialog. This is needed once because the
   app is ad-hoc signed, not Developer-ID signed/notarized, so Gatekeeper
   quarantines the download. If macOS still refuses, clear the quarantine
   flag in Terminal and launch normally:

   ```sh
   xattr -dr com.apple.quarantine /Applications/BPB.app
   ```

5. Pick **Proxy** or **Set system proxy** mode and connect. In Set system
   proxy mode BPB points the macOS web/secure/SOCKS proxies at
   `127.0.0.1:<port>` for every enabled network service and restores the
   previous settings on disconnect (and on the next launch if the app died
   while connected).

Notes:

- **SNI Spoof** needs root on macOS (raw packet injection). Quit BPB and
  relaunch it from Terminal:
  `sudo /Applications/BPB.app/Contents/MacOS/BPB`
  There is no in-app elevation yet.
- **VPN (TUN) mode, per-app proxy and Browser Dialer are not available** on
  macOS in this milestone; the UI only offers the proxy modes.
- Logs, Tor/Psiphon data and the system-proxy backup live in
  `~/Library/Application Support/BPB VPN/`.

## Build on GitHub Actions (the normal route)

`.github/workflows/macos.yml` runs on a `macos-15` Apple Silicon runner
(Xcode preinstalled there) when pushed to the `macos-port` branch or started
manually from the Actions tab. It:

1. fetches geo data, Tor bridges and the macOS arm64 Tor expert bundle,
2. builds `bpb-core` and `bpb-psiphon` for `darwin/arm64`
   (`scripts/build_core.py macos-arm64`, `scripts/build_psiphon.py macos-arm64`),
3. runs `flutter analyze` and `flutter test`,
4. builds the Flutter macOS app (`flutter build macos --release`),
5. stages core/Psiphon/Tor/geo files into `BPB.app/Contents/MacOS`,
   ad-hoc signs the nested binaries and the bundle
   (`codesign --force --deep --sign -`; arm64 macOS refuses unsigned code),
6. packages a drag-to-Applications `.dmg` (app + `/Applications` symlink,
   `hdiutil create`) plus a `.zip`, and uploads both as the
   **macos-arm64-dist** artifact.

No secrets are required. Nothing is pushed or released automatically beyond
the branch you push yourself.

## Build locally on a Mac (optional, needs Xcode)

Only needed for development. Flutter macOS builds require full Xcode, not
just Command Line Tools:

```sh
# Install Xcode from the App Store, then:
sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
sudo xcodebuild -license accept
# Install Flutter 3.47.7 (the version CI pins) and Go (core/go.mod), then:
git checkout macos-port
python3 scripts/fetch_geo.py
python3 scripts/fetch_tor_bridges.py
python3 scripts/fetch_tor.py macos arm64
python3 scripts/build_core.py macos-arm64
python3 scripts/build_psiphon.py macos-arm64
flutter pub get --enforce-lockfile
flutter analyze && flutter test
flutter build macos --release --no-pub
VERSION=1.4.1 python3 scripts/build_macos.py --arch arm64 --skip-flutter-build
# -> dist/bpb-1.4.1-macos-arm64.dmg and .zip
```

## What changed in this milestone

- `macos/` Flutter scaffold (bundle id `com.bpb.vpn`, product name `BPB`,
  App Sandbox disabled — see below).
- Shared desktop layer: the Windows core/logs/utility/system-proxy services
  moved to `lib/services/desktop/` and were generalized (`DesktopCore` with
  platform label, executable name and optional `wintun.dll`); the old
  `lib/services/windows/` files are typedef shims so Windows code and tests
  are unchanged.
- `lib/services/macos/platform.dart`: macOS platform services mirroring
  Windows — system proxy via `networksetup` (per-service backup/restore),
  file dialogs via `osascript`, open URL via `open`, version from
  `Info.plist`, MITM CA install via `security add-trusted-cert`, geo-asset
  staging with SHA-256 checks, root check (`uid == 0`).
- `VpnChannel`, scanner, Tor install, app state and UI now treat macOS as a
  desktop platform: proxy modes run the core process, system proxy is
  recovered on launch, SNI Spoof is selectable (root required), Browser
  Dialer/per-app/VPN mode are gated off, and a stored VPN mode runs as
  Set system proxy instead of failing.
- Xray config builder takes `isMacOS` and never emits a TUN inbound there
  until utun/routing/DNS exist.
- Build scripts: `macos-arm64`/`macos-x64` targets in `build_core.py` and
  `build_psiphon.py`, macOS expert bundle in `fetch_tor.py`, new
  `scripts/build_macos.py` (stage + ad-hoc sign + DMG/ZIP), and the
  `.github/workflows/macos.yml` workflow above.
- Update checker recognizes `-macos-<arch>.zip` release assets; in-app
  update install remains Windows-only (macOS opens the release page).

## Audit: what blocked macOS, and what still does

| Area | State |
| --- | --- |
| Flutter scaffold | Added `macos/`; App Sandbox is **off** because the app spawns the core/Tor/Psiphon and runs `networksetup`/`osascript`/`security`. A sandboxed build would need a privileged helper + entitlements redesign. |
| Core build | Pure Go, `CGO_ENABLED=0`, cross-compiles to `darwin/arm64` from any OS. |
| TUN / routing / DNS | **Not done.** Windows uses Wintun + Xray auto-routing + WFP leak block. macOS needs utun creation (root or NetworkExtension), routing-table and DNS changes, IPv6 handling and leak protection. Until then VPN mode is gated off. |
| System proxy | Done via `networksetup`, with backup/restore. Unverified: whether changing proxy settings prompts for admin on current macOS for every service type — test on a real Mac. |
| Tray / menu bar | Not done; Windows tray stays Windows-only. macOS menu-bar item is future work. |
| File dialogs | Done via `osascript` (save/pick), matching the Windows save-dialog behaviour for share/export. |
| Updater | Check works; install is manual (download DMG) — no in-app macOS updater yet. |
| Tor / Psiphon | arm64 binaries: Tor expert bundle `macos-aarch64`, Psiphon built from source for `darwin/arm64`. Staged in `Contents/MacOS`, ad-hoc signed with the bundle. Runtime behaviour still needs on-device testing. |
| Signing / notarization | Ad-hoc only. Distribution needs a Developer ID certificate, hardened runtime, notarization + stapling; without it Gatekeeper quarantine + right-click Open applies. |
| Per-app split tunneling | Not available. macOS has no Android-style per-app VPN rules; it would need NetworkExtension (app proxy / content filter) with special entitlements and signing. |
| SNI Spoofing | sing-box `tlsspoof` supports macOS as root, in proxy modes (same restriction as Windows). Needs a privileged helper for a normal GUI launch; today: relaunch with `sudo`. Interaction with a future TUN mode is untested. |
| Writable files in the bundle | Geo assets are staged next to the executable (like Windows). Updating them in place can fail or invalidate the signature in a signed/read-only bundle; moving writable assets to Application Support is roadmap work. |

## Roadmap

1. On-device verification of this milestone: Proxy + Set system proxy,
   proxy restore on quit/crash, Tor/Psiphon exits, scanner, DNS check,
   SNI Spoof under `sudo`, `networksetup` admin-prompt behaviour.
2. Privileged helper (SMJobBless/LaunchDaemon or a NetworkExtension) so
   SNI Spoof — and later TUN — don't require running the whole GUI as root.
3. TUN mode: utun interface, routes, DNS, leak protection/kill switch,
   IPv6, then re-enable VPN mode in the UI.
4. Menu-bar item, login item, in-app updater, DMG polish (background,
   icon positions).
5. Developer ID signing, hardened runtime entitlements, notarization,
   stapling; revisit App Sandbox with the helper in place.
6. Move writable assets (geo data, MITM CA) out of the app bundle into
   Application Support.
7. Per-app split tunneling via NetworkExtension, if entitlements allow.

CI note: the first macOS workflow run was cancelled while queued (no runner assigned); retriggering.
