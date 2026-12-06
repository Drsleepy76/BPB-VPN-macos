import 'dart:convert';
import 'dart:ffi' show Abi;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'mitm_ca.dart';
import 'xray/builds/constants.dart' show localProxyPort;
import 'windows_core.dart';
import 'windows_exit.dart';
import 'windows_platform.dart';
import 'windows_utility.dart';

enum VpnStatus { disconnected, connecting, connected, disconnecting }

class VpnStateEvent {
  final VpnStatus status;
  final String? error;
  final DateTime? connectedAt;

  /// What the Psiphon / Tor exit is doing ("Tor 45% · Loading relay descriptors",
  /// "Psiphon reconnecting…"); null otherwise.
  final String? detail;
  const VpnStateEvent(this.status, this.error, this.connectedAt, this.detail);
}

class InstalledApp {
  final String packageName;
  final String label;
  final bool isSystem;
  final Uint8List? icon;
  const InstalledApp(this.packageName, this.label, this.isSystem, this.icon);
}

/// Bridge to the Android VPN service and BPB core (see MainActivity.kt).
class VpnChannel {
  static const _methods = MethodChannel('bpb/core');
  static const _events = EventChannel('bpb/state');
  static bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static Stream<VpnStateEvent> get states =>
      (_isWindows
              ? WindowsCore.instance.events
              : _events.receiveBroadcastStream())
          .map((e) {
            final map = Map<String, dynamic>.from(e as Map);
            if (_isWindows && map['state'] == 'disconnected') {
              _restoreSystemProxy();
            }
            final at = (map['connectedAt'] as num?)?.toInt() ?? 0;
            return VpnStateEvent(
              VpnStatus.values.byName(map['state'] as String),
              map['error'] as String?,
              at > 0 ? DateTime.fromMillisecondsSinceEpoch(at) : null,
              map['detail'] as String?,
            );
          });

  static void _restoreSystemProxy() {
    WindowsPlatform.restoreSystemProxy().catchError((_) {});
  }

  /// Puts back the system proxy a previous run left set (Windows).
  static Future<void> recoverSystemProxy() async {
    if (_isWindows) await WindowsPlatform.restoreSystemProxy();
  }

  static Map<String, dynamic> configForDisplay(
    Map<String, dynamic> config, {
    required bool proxyOnly,
  }) => _isWindows
      ? WindowsCore.instance.prepareConfig(config, proxyOnly: proxyOnly)
      : config;

  /// Asks for VPN permission if needed; true when granted.
  /// Asks for notification permission and, when [vpn], the VPN permission.
  static Future<bool> prepare({bool vpn = true}) async {
    if (_isWindows) {
      if (vpn && !await WindowsPlatform.isAdministrator()) {
        throw StateError(
          'VPN mode needs administrator rights. Close BPB, restart it with '
          'Run as administrator, then connect again. Proxy modes do not need this.',
        );
      }
      return true;
    }
    return await _methods.invokeMethod<bool>('prepare', {'vpn': vpn}) ?? false;
  }

  static Future<void> start({
    required Map<String, dynamic> config,
    required String remark,
    required String perAppMode,
    required List<String> apps,
    required int mtu,
    bool appendHttpProxy = false,
    bool proxyOnly = false,
    String? exit,
    bool exitDirect = false,
    String exitRegion = '',
    String? torBridge,
    List<String> torCustomBridges = const [],
    Map<String, dynamic>? psiphonConfig,
    String? sshConfig,
    bool browserDialer = false,
    bool verifyConnection = false,
    bool systemProxy = false,
  }) async {
    if (_isWindows) {
      if (perAppMode != 'off' || browserDialer) {
        throw UnsupportedError(
          'This connection option is not yet available on Windows.',
        );
      }
      await WindowsCore.instance.start(
        config,
        proxyOnly: proxyOnly,
        verify: verifyConnection,
        sshConfig: sshConfig,
        exit: exit == null
            ? null
            : WindowsExitOptions(
                name: exit,
                direct: exitDirect,
                region: exitRegion,
                torBridge: torBridge,
                torCustomBridges: torCustomBridges,
                psiphonConfig: psiphonConfig,
              ),
      );
      if (systemProxy) {
        try {
          await WindowsPlatform.setSystemProxy(localProxyPort);
        } catch (_) {
          await WindowsCore.instance.stop();
          rethrow;
        }
      }
      return;
    }
    return _methods.invokeMethod('start', {
      'config': jsonEncode(config),
      'remark': remark,
      'perAppMode': perAppMode,
      'apps': apps,
      'mtu': mtu,
      'appendHttpProxy': appendHttpProxy,
      'proxyOnly': proxyOnly,
      // Starts that exit process ("psiphon" / "tor"); null for none.
      'exit': exit,
      // The Psiphon / Tor type: the exit connects by itself, not through Xray's psiphon-in / tor-in.
      'exitDirect': exitDirect,
      // The exit's region; "" for the fastest.
      'exitRegion': exitRegion,
      // Tor type: direct, a built-in bridge transport, or custom (torCustomBridges).
      'torBridge': torBridge,
      'torCustomBridges': torCustomBridges,
      // Psiphon config fields for the mode, added to the app's psiphon_config.json (see PsiphonExit.kt).
      'psiphonConfig': psiphonConfig == null ? null : jsonEncode(psiphonConfig),
      'sshConfig': sshConfig,
      // Worker's Browser Dialer: Xray's WebSockets are opened by a WebView (see BrowserDialer.kt).
      'browserDialer': browserDialer,
      'verifyConnection': verifyConnection,
    });
  }

  /// Tests a DNS server through the Go networking module. Latency is the DNS lookup time;
  /// null latency means the server failed its DNS lookup or HTTP 204 validation.
  static Future<({bool ok, double? latency})> checkDns(
    Map<String, dynamic> request,
  ) async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android && !_isWindows)) {
      throw UnsupportedError(
        'DNS server testing is currently available on Android and Windows only.',
      );
    }
    final Map<String, dynamic> response;
    if (_isWindows) {
      response = await WindowsUtility.instance.checkDns(request);
    } else {
      final raw = await _methods.invokeMethod<String>(
        'checkDns',
        jsonEncode(request),
      );
      if (raw == null) throw StateError('DNS test returned no result.');
      response = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    }
    final ok = response['ok'] == true;
    final latency = response['latency'];
    return (ok: ok, latency: ok && latency is num ? latency.toDouble() : null);
  }

  /// The end of Xray's log for the current/last connection.
  static Future<String> readLog({String log = 'xray'}) async => _isWindows
      ? WindowsCore.instance.readLog(log)
      : await _methods.invokeMethod<String>('readLog', {'log': log}) ?? '';

  /// Bytes in each log ("xray", "tor", "psiphon") since the last connect.
  static Future<Map<String, int>> logSizes() async => _isWindows
      ? WindowsCore.instance.logSizes()
      : (await _methods.invokeMapMethod<String, int>('logSizes')) ?? const {};

  static Future<void> clearLog() => _isWindows
      ? WindowsCore.instance.clearLog()
      : _methods.invokeMethod('clearLog');

  /// Saves [content] as [name] and opens the share sheet so the user picks an app.
  static Future<void> shareFile({
    required String name,
    required String content,
    String title = 'Share',
  }) async {
    if (_isWindows) {
      await WindowsPlatform.saveFile(name: name, content: content);
      return;
    }
    await _methods.invokeMethod('shareFile', {
      'name': name,
      'content': content,
      'title': title,
    });
  }

  /// Saves [content] as [name] in Downloads (Android 7-9: a Save-as screen). Returns where
  /// it was saved, or null if the user cancelled.
  static Future<String?> saveFile({
    required String name,
    required String content,
  }) => _isWindows
      ? WindowsPlatform.saveFile(name: name, content: content)
      : _methods.invokeMethod<String>('saveFile', {
          'name': name,
          'content': content,
        });

  /// Opens the system file picker and returns the chosen file's name and text, or null if cancelled.
  static Future<({String name, String content})?> pickFile() async {
    if (_isWindows) return WindowsPlatform.pickFile();
    final file = await _methods.invokeMapMethod<String, String>('pickFile');
    if (file == null) return null;
    return (name: file['name'] ?? '', content: file['content'] ?? '');
  }

  static Future<void> stop() async {
    if (!_isWindows) return _methods.invokeMethod('stop');
    await WindowsCore.instance.stop();
    await WindowsPlatform.restoreSystemProxy();
  }

  /// Starts the setup wizard's Tor with [bridges]; returns its HTTP proxy port (SetupTor.kt).
  static Future<int> startSetupTor(List<String> bridges) async {
    if (_isWindows) {
      throw UnsupportedError('Setup wizard Tor is not available on Windows.');
    }
    return await _methods.invokeMethod<int>('startSetupTor', {
          'bridges': bridges,
        }) ??
        0;
  }

  /// The setup wizard's Tor: bootstrap progress (0-100), whether it runs, and why it stopped.
  static Future<({int progress, bool running, String? error})>
  setupTorStatus() async {
    if (_isWindows) {
      return (progress: 0, running: false, error: 'Not available on Windows');
    }
    final m =
        await _methods.invokeMapMethod<String, dynamic>('setupTorStatus') ??
        const {};
    return (
      progress: (m['progress'] as int?) ?? 0,
      running: m['running'] == true,
      error: m['error'] as String?,
    );
  }

  static Future<void> stopSetupTor() =>
      _isWindows ? Future<void>.value() : _methods.invokeMethod('stopSetupTor');

  /// Starts the local ECH gateway (networking/), used when Cloudflare can't be reached directly.
  static Future<void> startEchGateway() => _isWindows
      ? WindowsUtility.instance.startEchGateway()
      : _methods.invokeMethod('startEchGateway');

  /// Opens [url] in the browser; false if nothing could handle it.
  static Future<bool> openUrl(String url) async {
    try {
      if (_isWindows) return await WindowsPlatform.openUrl(url);
      return await _methods.invokeMethod<bool>('openUrl', {'url': url}) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Domain Fronting's CA files (bpb-cert.crt / .key) are in the app's storage.
  static Future<bool> mitmCaExists() async => _isWindows
      ? WindowsPlatform.mitmCaExists()
      : await _methods.invokeMethod<bool>('mitmCaExists') ?? false;

  static Future<void> saveMitmCa(MitmCa ca) => _isWindows
      ? WindowsPlatform.saveMitmCa(ca)
      : _methods.invokeMethod('saveMitmCa', {'cert': ca.cert, 'key': ca.key});

  /// Opens Android's CA install; on Android 11+ after saving bpb-cert.crt to Downloads,
  /// whose path it returns.
  static Future<String?> installMitmCa() => _isWindows
      ? WindowsPlatform.installMitmCa()
      : _methods.invokeMethod<String>('installMitmCa');

  /// Replaces Xray's geo files (geoip.dat, geosite.dat) with [files], each checked against its
  /// SHA-256 (hex) first: none is replaced unless all match. Xray uses them from its next start.
  static Future<void> saveGeoAssets(
    Map<String, ({Uint8List data, String sha256})> files,
  ) => _isWindows
      ? WindowsPlatform.saveGeoAssets(files)
      : _methods.invokeMethod('saveGeoAssets', {
          'files': {
            for (final e in files.entries)
              e.key: {'data': e.value.data, 'sha256': e.value.sha256},
          },
        });

  /// The cores' versions, from their own reports: Xray (e.g. 26.10.21) and
  /// the Psiphon (its core's module version) and Tor ("Tor version …") binaries; empty if unknown.
  static Future<({String xray, String psiphon, String tor})> versions() async {
    if (_isWindows) {
      final versions = await WindowsUtility.instance.versions();
      return (
        xray: versions['xray'] ?? '',
        psiphon: versions['psiphon'] ?? '',
        tor: versions['tor'] ?? '',
      );
    }
    final m =
        await _methods.invokeMapMethod<String, String>('versions') ?? const {};
    return (
      xray: m['xray'] ?? '',
      psiphon: m['psiphon'] ?? '',
      tor: m['tor'] ?? '',
    );
  }

  /// The installed app's version (from pubspec.yaml) and the phone's ABIs, preferred first.
  static Future<({String version, List<String> abis})> appInfo() async {
    if (_isWindows) {
      return (
        version: await WindowsPlatform.appVersion(),
        abis: [
          Abi.current() == Abi.windowsArm64 ? 'windows-arm64' : 'windows-x64',
        ],
      );
    }
    final m =
        await _methods.invokeMapMethod<String, dynamic>('appInfo') ?? const {};
    return (
      version: '${m['version'] ?? ''}',
      abis: (m['abis'] as List? ?? const []).map((e) => '$e').toList(),
    );
  }

  /// Delay in ms through the running tunnel.
  static Future<int> measureDelay() async {
    if (_isWindows) return WindowsCore.instance.measureDelay();
    final ms = await _methods.invokeMethod<int>('measureDelay');
    return ms ?? -1;
  }

  /// Get My IP through the running tunnel.
  static Future<({String ip, String? isp, String? countryCode})?> getMyIp(
    String url,
  ) async {
    final Map<String, dynamic>? geo = _isWindows
        ? await WindowsCore.instance.myIp(url)
        : await _methods.invokeMapMethod<String, String>('getMyIp', {
            'url': url,
          });
    if (geo == null) return null;
    final ip = geo['ip'] as String;
    final isp = geo['organization_name'] as String?;
    return (ip: ip, isp: isp, countryCode: geo['country_code'] as String?);
  }

  /// The SSH exit's server key (SHA256:…), pinned or learned on its first connection; "" if none.
  static Future<String> sshHostKey() async => _isWindows
      ? WindowsCore.instance.sshHostKey()
      : await _methods.invokeMethod<String>('sshHostKey') ?? '';

  /// Proxied traffic: bytes in the last second and since connecting, sampled by the
  /// VPN service (which also shows proxy and direct rates in its notification).
  static Future<({int up, int down, int totalUp, int totalDown})>
  traffic() async {
    if (_isWindows) return WindowsCore.instance.traffic();
    final m = await _methods.invokeMapMethod<String, int>('trafficStats');
    return (
      up: m?['proxyUp'] ?? 0,
      down: m?['proxyDown'] ?? 0,
      totalUp: m?['proxyUpTotal'] ?? 0,
      totalDown: m?['proxyDownTotal'] ?? 0,
    );
  }

  static Future<List<InstalledApp>> installedApps() async {
    if (_isWindows) {
      throw UnsupportedError('Per-app proxy is not available on Windows.');
    }
    final list =
        await _methods.invokeListMethod<Map>('installedApps') ?? const [];
    return list
        .map(
          (m) => InstalledApp(
            m['package'] as String,
            m['label'] as String,
            m['system'] as bool? ?? false,
            m['icon'] as Uint8List?,
          ),
        )
        .toList();
  }
}
