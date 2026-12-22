import 'dart:convert';
import 'dart:io';
import 'dart:ffi' show Abi;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'log_chunk.dart';
import 'mitm_ca.dart';
import 'psiphon/psiphon_config.dart';
import 'tor/tor_install.dart';
import 'xray/builds/constants.dart' show localProxyPort, torControlPort;
import 'windows/core.dart';
import 'windows/platform.dart';
import 'windows/system_proxy.dart';
import 'windows/utility.dart';
import 'core/controlled_launch.dart';

enum VpnStatus { disconnected, connecting, connected, disconnecting }

/// Windows VPN mode was started without administrator rights; the UI offers to restart elevated.
class AdminRequired extends StateError {
  AdminRequired()
    : super(
        'VPN mode needs administrator rights. Restart BPB as administrator, '
        'or use a proxy mode.',
      );
}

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

  static final _systemProxy = SystemProxyController(
    setSettings: WindowsPlatform.setSystemProxy,
    restoreSettings: WindowsPlatform.restoreSystemProxy,
  );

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
    _systemProxy.restore().catchError((_) {});
  }

  /// Puts back the system proxy a previous run left set (Windows).
  static Future<void> recoverSystemProxy() async {
    if (_isWindows) await _systemProxy.restore();
  }

  /// Asks for VPN permission if needed; true when granted.
  /// Asks for notification permission and, when [vpn], the VPN permission.
  static Future<bool> prepare({bool vpn = true}) async {
    if (_isWindows) {
      if (vpn && !await WindowsPlatform.isAdministrator()) {
        throw AdminRequired();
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
    Map<String, dynamic>? sniSpoof,
    bool verifyConnection = false,
    bool systemProxy = false,
  }) async {
    final controlled = await _buildControlledLaunch(
      exit: exit,
      direct: exitDirect,
      region: exitRegion,
      torBridge: torBridge,
      torCustomBridges: torCustomBridges,
      psiphonExtra: psiphonConfig,
    );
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
        sniSpoof: sniSpoof,
        controlled: controlled,
      );
      if (systemProxy) {
        try {
          await _systemProxy.set(localProxyPort);
        } catch (_) {
          await WindowsCore.instance.stop();
          rethrow;
        }
      } else {
        // A restart from System proxy to another mode: put the previous proxy back
        // (nothing to do when none was set).
        await _systemProxy.restore().catchError((_) {});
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
      // The service keeps it as text, to restart without the app (see ConfigStore).
      'controlled': controlled == null ? null : jsonEncode(controlled.toJson()),
      'sshConfig': sshConfig,
      // Worker's Browser Dialer: Xray's WebSockets are opened by a WebView (see BrowserDialer).
      'browserDialer': browserDialer,
      'verifyConnection': verifyConnection,
    });
  }

  static Future<ControlledLaunch?> _buildControlledLaunch({
    required String? exit,
    required bool direct,
    required String region,
    required String? torBridge,
    required List<String> torCustomBridges,
    required Map<String, dynamic>? psiphonExtra,
  }) async {
    if (exit == null) return null;
    if (exit == 'tor') {
      final install = await TorInstall.locate();
      final dataDir = '${install.dataRoot}${Platform.pathSeparator}tor';
      final torConfig = await install.torConfig(
        region: region,
        direct: direct,
        bridge: torBridge,
        customBridges: torCustomBridges,
      );
      return TorLaunch(
        binary: install.executable,
        dataDir: dataDir,
        direct: direct,
        torrc: torConfig.toTorrc(),
        controlPort: torControlPort,
        // Tor writes its cookie into its own DataDirectory.
        cookiePath:
            '${torConfig.dataDirectory}${Platform.pathSeparator}control_auth_cookie',
        workingDir: direct && torConfig.bridges.isNotEmpty
            ? install.workingDirectory
            : null,
      );
    }
    if (exit == 'psiphon') {
      if (_isWindows) {
        final assets = File(Platform.resolvedExecutable).parent.path;
        final root = Platform.environment['LOCALAPPDATA'];
        if (root == null || root.isEmpty) {
          throw StateError('LOCALAPPDATA is required for Psiphon data.');
        }
        final dataDir =
            '$root${Platform.pathSeparator}BPB VPN${Platform.pathSeparator}psiphon';
        final base = jsonDecode(
          await File('$assets${Platform.pathSeparator}psiphon_config.json')
              .readAsString(),
        );
        return PsiphonLaunch(
          binary: '$assets${Platform.pathSeparator}bpb-psiphon.exe',
          dataDir: dataDir,
          direct: direct,
          config: buildPsiphonConfig(
            base: Map<String, dynamic>.from(base as Map),
            dataDir: dataDir,
            region: region,
            direct: direct,
            clientPlatform: 'Windows_BPB',
            extra: psiphonExtra,
          ),
        );
      }
      final env = await _methods.invokeMapMethod<String, String?>(
        'psiphonEnvironment',
      );
      final libDir = env?['libDir'];
      final filesDir = env?['filesDir'];
      final baseText = env?['psiphonConfig'];
      if (libDir == null || filesDir == null || baseText == null) {
        throw StateError('Psiphon is not available.');
      }
      final dataDir = '$filesDir${Platform.pathSeparator}psiphon';
      final base = jsonDecode(baseText);
      return PsiphonLaunch(
        binary: '$libDir${Platform.pathSeparator}libpsiphon.so',
        dataDir: dataDir,
        direct: direct,
        config: buildPsiphonConfig(
          base: Map<String, dynamic>.from(base as Map),
          dataDir: dataDir,
          region: region,
          direct: direct,
          clientPlatform: 'Android_BPB',
          extra: psiphonExtra,
        ),
      );
    }
    throw StateError('Unknown controlled core: $exit');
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
  /// The whole lines of [log] after [offset] bytes; [head] is the one the previous read gave
  /// (see [LogChunk]).
  static Future<LogChunk> readLog({
    String log = 'xray',
    int offset = 0,
    String head = '',
  }) async {
    if (_isWindows) {
      return WindowsCore.instance.readLog(log, offset: offset, head: head);
    }
    final map = await _methods.invokeMapMethod<Object?, Object?>('readLog', {
      'log': log,
      'offset': offset,
      'head': head,
    });
    return map == null ? LogChunk.empty : LogChunk.fromMap(map);
  }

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
    await _systemProxy.restore();
  }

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

  /// Android: whether the app is exempt from battery optimization.
  static Future<bool> isIgnoringBatteryOptimizations() async =>
      await _methods.invokeMethod<bool>('isIgnoringBatteryOptimizations') ??
      false;

  /// Android: asks for the exemption, or opens the system list to undo it.
  static Future<void> batteryOptimizationSettings() =>
      _methods.invokeMethod<void>('batteryOptimizationSettings');
}
