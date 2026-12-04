import 'stream.dart';

// Inbounds (https://xtls.github.io/en/config/inbound.html). Every protocol is a class that owns
// its `settings`; the base writes the rest of the inbound object.

/// Sniffing of an inbound (SniffingObject): the protocols [destOverride] reads the destination from.
class Sniffing {
  const Sniffing({required this.destOverride, this.routeOnly = true});

  final List<String> destOverride;
  final bool routeOnly;

  Map<String, dynamic> toJson() => {
    'enabled': true,
    'destOverride': destOverride,
    'routeOnly': routeOnly,
  };
}

abstract class Inbound {
  const Inbound({
    required this.tag,
    this.listen,
    this.port,
    this.sniffing,
    this.streamSettings,
  });

  final String tag;

  /// No listen address means all interfaces.
  final String? listen;
  final int? port;
  final Sniffing? sniffing;
  final StreamSettings? streamSettings;

  String get protocol;

  Map<String, dynamic> get settings;

  Map<String, dynamic> toJson() {
    final stream = streamSettings?.toJson();
    return {
      'tag': tag,
      'listen': ?listen,
      'port': ?port,
      'protocol': protocol,
      'settings': settings,
      if (stream != null && stream.isNotEmpty) 'streamSettings': stream,
      'sniffing': ?sniffing?.toJson(),
    };
  }
}

/// The VPN device.
class Tun extends Inbound {
  const Tun({
    required super.tag,
    super.sniffing,
    required this.name,
    required this.mtu,
    this.gateway = const [],
    this.dns = const [],
    this.autoSystemRoutingTable = const [],
    this.autoSystemWfpBlockLeak = const [],
    this.autoOutboundsInterface,
  });

  final String name;
  final int mtu;
  final List<String> gateway;
  final List<String> dns;
  final List<String> autoSystemRoutingTable;
  final List<String> autoSystemWfpBlockLeak;
  final String? autoOutboundsInterface;

  @override
  String get protocol => 'tun';

  @override
  Map<String, dynamic> get settings => {
    'name': name,
    'MTU': mtu,
    if (gateway.isNotEmpty) 'gateway': gateway,
    if (dns.isNotEmpty) 'dns': dns,
    if (autoSystemRoutingTable.isNotEmpty)
      'autoSystemRoutingTable': autoSystemRoutingTable,
    if (autoSystemWfpBlockLeak.isNotEmpty)
      'autoSystemWfpBlockLeak': autoSystemWfpBlockLeak,
    if (autoOutboundsInterface != null)
      'autoOutboundsInterface': autoOutboundsInterface,
  };
}

/// SOCKS and HTTP on one port, with password auth when [account] is given.
///
/// [ip] is what SOCKS answers UDP ASSOCIATE with; without it Xray answers with the connection's
/// own local address, which LAN clients need, so only loopback-only inbounds set it.
/// [omitDefaultAuth] leaves out `auth: noauth` (Xray's default).
class Mixed extends Inbound {
  const Mixed({
    required super.tag,
    super.listen,
    required int super.port,
    super.sniffing,
    super.streamSettings,
    this.account,
    this.ip,
    this.udp = true,
    this.omitDefaultAuth = false,
  });

  final ({String user, String pass})? account;
  final String? ip;
  final bool? udp;
  final bool omitDefaultAuth;

  @override
  String get protocol => 'mixed';

  @override
  Map<String, dynamic> get settings => {
    if (account != null || !omitDefaultAuth)
      'auth': account == null ? 'noauth' : 'password',
    if (account != null)
      'accounts': [
        {'user': account!.user, 'pass': account!.pass},
      ],
    'udp': ?udp,
    'ip': ?ip,
  };
}

/// Listens on [port], terminates TLS ([security]) and sends the TCP connection to its original
/// destination (followRedirect) on [rewritePort]. The settings are written with the legacy
/// `network` / `port` keys, which Xray still reads as `allowedNetwork` / `rewritePort`.
class Tunnel extends Inbound {
  Tunnel({
    required super.tag,
    required int super.port,
    required this.rewritePort,
    List<String>? alpn,
    List<Certificate>? certificates,
  }) : super(
         streamSettings: StreamSettings(
           security: Tls(alpn: alpn, certificates: certificates),
         ),
       );

  final int rewritePort;

  @override
  String get protocol => 'tunnel';

  @override
  Map<String, dynamic> get settings => {
    'network': 'tcp',
    'port': rewritePort,
    'followRedirect': true,
  };
}
