import 'dart:convert';

/// The one control port of every Tor in the app (the exit and the wizard's; never both at
/// once). TorExit.kt follows it on Android.
const torControlPort = 10831;

/// The wizard's HTTP CONNECT proxy (Dart's HttpClient has no SOCKS).
const torHttpPort = 10832;

/// The torrc for every platform and every use of Tor (the exit, the setup wizard's Tor). Only
/// what differs between them is a parameter. Tor logs to stdout.
class TorConfig {
  const TorConfig({
    required this.dataDirectory,
    this.ownerPid,
    this.socksPort,
    this.httpTunnelPort,
    this.dnsPort,
    this.controlPort,
    this.geoip,
    this.geoip6,
    this.region = '',
    this.upstreamSocksPort,
    this.bridges = const [],
    this.lyrebird = '',
  });

  final String dataDirectory;

  /// Tor exits by itself when this process does. Null: the one that starts Tor adds it (the
  /// Android service, which can restart without the app).
  final int? ownerPid;

  /// Null: no SOCKS port.
  final int? socksPort;

  /// Plain HTTP CONNECT, which Dart's HttpClient speaks (it has no SOCKS).
  final int? httpTunnelPort;
  final int? dnsPort;

  /// Opens the control port, authenticated by the cookie in [dataDirectory].
  final int? controlPort;
  final String? geoip;
  final String? geoip6;

  /// Two-letter exit country; empty for the fastest.
  final String region;

  /// Reach relays through this local SOCKS5 proxy (Xray's tor-in), instead of directly.
  final int? upstreamSocksPort;
  final List<String> bridges;

  /// The pluggable transports binary as Tor should exec it (relative to its working directory
  /// on Windows).
  final String lyrebird;

  String toTorrc() {
    final lines = [
      'DataDirectory ${_quote(dataDirectory)}',
      'SocksPort ${socksPort == null ? '0' : '127.0.0.1:$socksPort'}',
      if (httpTunnelPort != null) 'HTTPTunnelPort 127.0.0.1:$httpTunnelPort',
      if (dnsPort != null) 'DNSPort 127.0.0.1:$dnsPort',
      if (geoip != null) 'GeoIPFile ${_quote(geoip!)}',
      if (geoip6 != null) 'GeoIPv6File ${_quote(geoip6!)}',
      if (controlPort != null) ...[
        'ControlPort 127.0.0.1:$controlPort',
        'CookieAuthentication 1',
      ],
      'Log notice stdout',
      'ClientOnly 1',
      'AvoidDiskWrites 1',
      if (ownerPid != null) '__OwningControllerProcess $ownerPid',
      if (region.isNotEmpty) ...[
        'ExitNodes {${region.toLowerCase()}}',
        'StrictNodes 1',
      ],
      if (upstreamSocksPort != null) 'Socks5Proxy 127.0.0.1:$upstreamSocksPort',
      if (bridges.isNotEmpty) ...[
        'UseBridges 1',
        'ClientTransportPlugin meek_lite,obfs4,webtunnel exec $lyrebird',
        'ClientTransportPlugin snowflake exec $lyrebird',
        for (final bridge in bridges) 'Bridge $bridge',
      ],
    ];
    return '${lines.join('\n')}\n';
  }

  static String _quote(String path) =>
      '"${path.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
}

/// The bridges for a Tor type: Tor's built-in ones of a transport ("snowflake",
/// "snowflake-amp", "obfs4", "meek") from pt_config.json, or [custom] (the user's own) for
/// "custom". None for null or "direct".
Future<List<String>> resolveTorBridges({
  required String? type,
  required List<String> custom,
  required Future<String> Function() readPtConfig,
}) async {
  if (type == null || type == 'direct') return [];
  late List<String> bridges;
  if (type == 'custom') {
    bridges = custom;
  } else {
    final json = jsonDecode(await readPtConfig());
    final entries = json is Map ? json['bridges'] : null;
    final value = entries is Map
        ? entries[type == 'snowflake-amp' ? 'snowflake' : type]
        : null;
    if (value is! List || value.any((item) => item is! String)) {
      throw StateError('No built-in $type bridges.');
    }
    bridges = value.cast<String>();
    if (type == 'snowflake-amp') {
      bridges = bridges.map(snowflakeAmpBridge).toList();
    }
  }
  if (bridges.isEmpty ||
      bridges.any(
        (bridge) => bridge.trim().isEmpty || bridge.contains(RegExp(r'[\r\n]')),
      )) {
    throw StateError('Invalid Tor bridges.');
  }
  return bridges;
}

/// Lyrebird takes no command-line flags: the rendezvous is set with bridge-line arguments.
String snowflakeAmpBridge(String bridge) {
  final parts = bridge.split(RegExp(r'\s+')).where((part) {
    final key = part.split('=').first;
    return !{'url', 'front', 'fronts', 'ampcache'}.contains(key);
  });
  return '${parts.join(' ')} url=https://snowflake-broker.torproject.net/ '
      'ampcache=https://cdn.ampproject.org/ front=www.google.com';
}
