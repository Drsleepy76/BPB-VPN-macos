import 'dart:io';

import 'package:flutter/services.dart';

import '../xray/builds/constants.dart';
import 'tor_config.dart';

/// Where Tor is on this platform, and where it keeps its data.
class TorInstall {
  const TorInstall({
    required this.executable,
    required this.lyrebird,
    required this.dataRoot,
    this.workingDirectory,
    this.readPtConfig,
    this.geoip,
    this.geoip6,
  });

  final String executable;

  /// The pluggable transports binary as Tor execs it.
  final String lyrebird;
  final String dataRoot;

  /// Where Tor must run when it uses bridges (Windows: next to lyrebird); null for anywhere.
  final String? workingDirectory;

  /// Tor's built-in bridges (pt_config.json).
  final Future<String> Function()? readPtConfig;
  final String? geoip;
  final String? geoip6;

  /// Tor Project's expert bundle next to the app (tor-expert/, see the Windows build).
  factory TorInstall.windows(String assets, String dataRoot) {
    final tor = _join(assets, 'tor-expert');
    final bin = _join(tor, 'tor');
    final transports = _join(bin, 'pluggable_transports');
    return TorInstall(
      executable: _join(bin, 'tor.exe'),
      lyrebird: r'.\lyrebird.exe',
      dataRoot: dataRoot,
      workingDirectory: transports,
      readPtConfig: () =>
          File(_join(transports, 'pt_config.json')).readAsString(),
      geoip: _join(_join(tor, 'data'), 'geoip'),
      geoip6: _join(_join(tor, 'data'), 'geoip6'),
    );
  }

  /// Tor Project's expert bundle next to the app (tor-expert/, see the macOS build).
  /// Same layout as Windows, without the .exe suffixes; data in Application Support.
  factory TorInstall.macos(String assets, String dataRoot) {
    final tor = _join(assets, 'tor-expert');
    final bin = _join(tor, 'tor');
    final transports = _join(bin, 'pluggable_transports');
    return TorInstall(
      executable: _join(bin, 'tor'),
      lyrebird: './lyrebird',
      dataRoot: dataRoot,
      workingDirectory: transports,
      readPtConfig: () =>
          File(_join(transports, 'pt_config.json')).readAsString(),
      geoip: _join(_join(tor, 'data'), 'geoip'),
      geoip6: _join(_join(tor, 'data'), 'geoip6'),
    );
  }

  /// libtor.so / liblyrebird.so of the APK, geoip and pt_config.json from its assets (see
  /// scripts/fetch_tor.py).
  factory TorInstall.android(
    String libDir,
    String filesDir,
    String? ptConfig,
  ) => TorInstall(
    executable: _join(libDir, 'libtor.so'),
    lyrebird: _join(libDir, 'liblyrebird.so'),
    dataRoot: filesDir,
    readPtConfig: ptConfig == null ? null : () async => ptConfig,
    geoip: _join(filesDir, 'tor_geoip'),
    geoip6: _join(filesDir, 'tor_geoip6'),
  );

  static Future<TorInstall> locate() async {
    if (Platform.isWindows) {
      final root = Platform.environment['LOCALAPPDATA'];
      if (root == null || root.isEmpty) {
        throw StateError('LOCALAPPDATA is required for Tor data.');
      }
      return TorInstall.windows(
        File(Platform.resolvedExecutable).parent.path,
        _join(root, 'BPB VPN'),
      );
    }
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home == null || home.isEmpty) {
        throw StateError('HOME is required for Tor data.');
      }
      return TorInstall.macos(
        File(Platform.resolvedExecutable).parent.path,
        _join(_join(_join(home, 'Library'), 'Application Support'), 'BPB VPN'),
      );
    }
    if (Platform.isAndroid) {
      final env = await const MethodChannel('bpb/core')
          .invokeMapMethod<String, String?>('torEnvironment');
      final libDir = env?['libDir'];
      final filesDir = env?['filesDir'];
      if (libDir == null || filesDir == null) {
        throw StateError('Tor is not available.');
      }
      return TorInstall.android(libDir, filesDir, env?['ptConfig']);
    }
    throw UnsupportedError('Tor is not available on this platform.');
  }

  /// The Tor config for a connection, generated in Dart. The core writes/runs it.
  Future<TorConfig> torConfig({
    required String region,
    required bool direct,
    required String? bridge,
    required List<String> customBridges,
  }) async => TorConfig(
    dataDirectory: _join(_join(dataRoot, 'tor'), 'data'),
    socksPort: exitPort,
    dnsPort: exitDnsPort,
    controlPort: torControlPort,
    geoip: geoip,
    geoip6: geoip6,
    region: region,
    upstreamSocksPort: direct ? null : exitUpstreamPort,
    bridges: await resolveTorBridges(
      type: direct ? bridge : null,
      custom: customBridges,
      readPtConfig:
          readPtConfig ?? () async => throw StateError('No built-in bridges.'),
    ),
    lyrebird: lyrebird,
  );

  static String _join(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';
}
