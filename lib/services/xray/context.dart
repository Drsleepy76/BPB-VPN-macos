import 'dart:io';
import 'dart:math';

import '../../models/settings.dart';
import 'models.dart';
import 'selection.dart';

/// Everything a build reads, fixed for one build: the settings, the connection type and the exit
/// it uses. The source of truth for `builds/`, the only layer that reads it; transport,
/// outbounds, inbounds, dns, routing and skeleton get plain values.
class XrayContext {
  final Profile profile;
  final DeviceSettings device;

  /// The worker to connect to and its VLESS UUID; null for WARP / Serverless only.
  final ActiveWorker? worker;
  final String? uuid;
  final List<String> defaultPrivateDnsServers;
  final HostResolver resolver;
  final Random random;

  /// The connection type being built.
  final ConnectionMode mode;

  /// Whether this build targets the Windows system TUN rather than Android's VpnService TUN.
  final bool isWindows;

  /// Whether this build targets macOS, where TUN mode is not wired up yet: builds are
  /// proxy-only there, whatever the stored app mode says.
  final bool isMacOS;

  /// The exit for the connection being built (see [exitFor]).
  final ExitNode exit;

  /// The Psiphon / Tor type: the exit process connects by itself (the app is outside the VPN),
  /// and the socks outbound to it is the "proxy".
  final bool exitType;

  const XrayContext({
    required this.profile,
    required this.device,
    required this.resolver,
    required this.random,
    this.worker,
    this.uuid,
    this.defaultPrivateDnsServers = const [],
    this.mode = ConnectionMode.worker,
    this.isWindows = false,
    this.isMacOS = false,
    this.exit = ExitNode.worker,
    this.exitType = false,
  });

  GeneralSettings get general => profile.general;
  VlessSettings get vless => profile.vless;
  WarpSettings get warp => profile.warp;
  MasqueSettings get masque => profile.masque;
  ServerlessSettings get serverless => profile.serverless;

  bool get isVpnMode => device.appMode == AppMode.vpn && !isMacOS;

  bool get isSlDns =>
      mode == ConnectionMode.serverless &&
      serverlessModeOf(device) == ServerlessMode.dns;

  bool get hasFakeSniResolver => serverless.dnsSettings.fakeSniServers;

  bool get isSlPacket =>
      mode == ConnectionMode.serverless &&
      serverlessModeOf(device) == ServerlessMode.packet;

  bool get isWarp => mode == ConnectionMode.warp;

  String get testSpeedInterval =>
      '${switch (mode) {
        ConnectionMode.warp => warp.speedTestInterval,
        ConnectionMode.masque => masque.speedTestInterval,
        _ => vless.speedTestInterval,
      }}s';

  /// Psiphon or Tor (as an exit or as the type).
  bool get isExitProcess => exit == ExitNode.psiphon || exit == ExitNode.tor;

  /// An exit process behind the connection: it reaches its servers through the psiphon-in /
  /// tor-in inbound, and the exit outbound leads to it.
  bool get chainedExit => isExitProcess && !exitType;

  /// Traffic leaves through the exit outbound: an exit process behind the connection, or the
  /// chain proxy.
  bool get hasExit => chainedExit || exit == ExitNode.chain;

  /// Where the exit's own connections enter routing, to go through the connection: the exit
  /// process's inbound (psiphon-in / tor-in), or chain-in, the chain proxy's loopback.
  String get exitInbound => '${exit.name}-in';

  /// Domain Fronting with a Psiphon / Tor exit: the regular config, the exit's connections fronted.
  bool get frontedExit =>
      mode == ConnectionMode.serverless &&
      serverlessModeOf(device) == ServerlessMode.domainFronting &&
      chainedExit;

  /// Anti-sanction DNS and rules: only with WARP / MASQUE / Serverless and the Default exit node
  /// (with Psiphon, Tor or a chain proxy those sites go through the exit like everything else).
  bool get antiSanction =>
      (mode == ConnectionMode.warp ||
          mode == ConnectionMode.masque ||
          mode == ConnectionMode.serverless) &&
      exit == ExitNode.worker;

  /// [address] (an IP, "[IPv6]" or a domain, optionally with a port) when IPv6 is on or it
  /// isn't an IPv6 address.
  bool allowedAddress(String address) {
    if (general.enableIpv6) return true;
    final host =
        RegExp(r'^\[([^\]]+)\]').firstMatch(address)?.group(1) ?? address;
    return InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6;
  }
}

/// Resolves [host] with the system resolver; returns an empty list on failure.
Future<List<String>> resolveWithSystem(
  String host, {
  required bool ipv6,
}) async {
  if (InternetAddress.tryParse(host) != null) return [host];
  try {
    final addrs = await InternetAddress.lookup(host)
        .timeout(const Duration(seconds: 5));
    return addrs
        .where(
          (a) =>
              a.type == InternetAddressType.IPv4 ||
              (ipv6 && a.type == InternetAddressType.IPv6),
        )
        .map((a) => a.address)
        .toSet()
        .toList();
  } catch (_) {
    return [];
  }
}
