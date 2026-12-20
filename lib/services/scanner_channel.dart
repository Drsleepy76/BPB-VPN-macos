import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'windows/core.dart';

enum ScanProtocol { vless, warp, masqueH2, masqueH3 }

extension ScanProtocolLabels on ScanProtocol {
  String get label => switch (this) {
    ScanProtocol.vless => 'VLESS · HTTP/1.1',
    ScanProtocol.warp => 'WARP · WireGuard',
    ScanProtocol.masqueH2 => 'MASQUE · HTTP/2',
    ScanProtocol.masqueH3 => 'MASQUE · HTTP/3',
  };

  String get wireName => switch (this) {
    ScanProtocol.vless => 'vless',
    ScanProtocol.warp => 'warp',
    ScanProtocol.masqueH2 => 'masque-h2',
    ScanProtocol.masqueH3 => 'masque-h3',
  };

  bool get isMasque =>
      this == ScanProtocol.masqueH2 || this == ScanProtocol.masqueH3;
  bool get isWarp => this == ScanProtocol.warp;
}

class ScanResult {
  final String ip;
  final double httpMillis;

  const ScanResult({required this.ip, required this.httpMillis});

  factory ScanResult.fromJson(Map<String, dynamic> json) => ScanResult(
    ip: json['ip'] as String,
    httpMillis: (json['httpMillis'] as num).toDouble(),
  );
}

class ScannerEvent {
  final String type;
  final String? phase;
  final int? completed;
  final int? total;
  final List<ScanResult> results;
  final String? message;

  const ScannerEvent({
    required this.type,
    this.phase,
    this.completed,
    this.total,
    this.results = const [],
    this.message,
  });

  factory ScannerEvent.fromJson(Map<String, dynamic> json) => ScannerEvent(
    type: json['type'] as String,
    phase: json['phase'] as String?,
    completed: (json['completed'] as num?)?.toInt(),
    total: (json['total'] as num?)?.toInt(),
    results: (json['results'] as List? ?? const [])
        .whereType<Map>()
        .map((item) => ScanResult.fromJson(Map<String, dynamic>.from(item)))
        .toList(),
    message: json['message'] as String?,
  );
}

class ScannerChannel {
  static const _methods = MethodChannel('bpb/core');
  static const _events = EventChannel('bpb/scanner');

  static bool get _isWindows =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  static Stream<ScannerEvent> get events => _isWindows
      ? WindowsCore.instance.scannerEvents.map(ScannerEvent.fromJson)
      : _events.receiveBroadcastStream().map(
          (event) => ScannerEvent.fromJson(
            Map<String, dynamic>.from(jsonDecode(event as String) as Map),
          ),
        );

  static bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android || _isWindows);

  static Future<void> start(Map<String, dynamic> options) async {
    _requirePlatform();
    if (_isWindows) return WindowsCore.instance.startScanner(options);
    final error = await _methods.invokeMethod<String>('scannerStart', {
      'config': jsonEncode(options),
    });
    if (error != null && error.isNotEmpty) throw StateError(error);
  }

  /// geoip:cloudflare from the geoip.dat Xray routes with, one CIDR per line.
  static Future<String> vlessCidrs() async {
    _requirePlatform();
    if (_isWindows) return WindowsCore.instance.scannerCidrs();
    return await _methods.invokeMethod<String>('scannerCidrs') ?? '';
  }

  static Future<void> pause() => _call('scannerPause');
  static Future<void> resume() => _call('scannerResume');
  static Future<void> stop() => _call('scannerStop');

  static Future<void> _call(String method) async {
    _requirePlatform();
    if (_isWindows) return WindowsCore.instance.scannerControl(method);
    final error = await _methods.invokeMethod<String>(method);
    if (error != null && error.isNotEmpty) throw StateError(error);
  }

  static void _requirePlatform() {
    if (!isSupported) {
      throw UnsupportedError(
        'Cloudflare scanning is currently available on Android and Windows only.',
      );
    }
  }
}

class ScannerAssets {
  static const warpPorts = [
    443,
    500,
    854,
    859,
    864,
    878,
    880,
    890,
    891,
    894,
    903,
    908,
    928,
    934,
    939,
    942,
    943,
    945,
    946,
    955,
    968,
    987,
    988,
    1002,
    1010,
    1014,
    1018,
    1070,
    1074,
    1180,
    1387,
    1701,
    1843,
    2371,
    2408,
    2506,
    3138,
    3476,
    3581,
    3854,
    4177,
    4198,
    4233,
    4443,
    4500,
    5279,
    5956,
    7103,
    7152,
    7156,
    7281,
    7559,
    8095,
    8319,
    8443,
    8742,
    8854,
    8886,
  ];

  static const masquePorts = [443, 500, 1701, 4500, 4443, 8443, 8095];
  static const vlessPorts = [443, 8443, 2053, 2083, 2087, 2096];

  /// WARP's endpoint ranges. The VLESS pool is geoip:cloudflare ([ScannerChannel.vlessCidrs]).
  static const warpCidrs = [
    '162.159.192.0/24',
    '162.159.195.0/24',
    '188.114.96.0/24',
    '188.114.97.0/24',
    '188.114.98.0/24',
    '188.114.99.0/24',
    '162.159.193.0/24',
    '2606:4700:d0::/64',
    '2606:4700:d1::/64',
    '2606:4700:100::/48',
  ];

  static const masqueCidrs = [
    '162.159.192.0/24',
    '162.159.193.0/24',
    '162.159.195.0/24',
    '162.159.196.0/24',
    '162.159.197.0/24',
    '162.159.198.0/24',
    '162.159.199.0/24',
    '162.159.204.0/24',
    '162.159.36.0/24',
    '162.159.46.0/24',
    '172.65.251.0/24',
    '188.114.96.0/24',
    '188.114.97.0/24',
    '188.114.98.0/24',
    '188.114.99.0/24',
    '2606:4700:102::/48',
    '2606:4700:103::/48',
    '2606:4700:d0::/48',
    '2606:4700:d1::/48',
  ];

  static Future<List<String>> loadCidrs({
    required ScanProtocol protocol,
  }) async {
    final List<String> raw = protocol.isMasque
        ? masqueCidrs
        : protocol.isWarp
        ? warpCidrs
        : (await ScannerChannel.vlessCidrs()).split('\n');

    final cidrs = raw
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toSet()
        .toList();
    if (cidrs.isEmpty) {
      throw StateError('The scanner CIDR list is empty.');
    }
    return cidrs;
  }

  static List<int> getPorts(ScanProtocol protocol) => protocol.isMasque
      ? masquePorts
      : protocol.isWarp
      ? warpPorts
      : vlessPorts;
}
