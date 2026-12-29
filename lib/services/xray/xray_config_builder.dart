import 'dart:math';

import '../../models/settings.dart';
import 'builds/build.dart';
import 'builds/constants.dart' as c;
import 'builds/scanner.dart' as scanner;
import 'context.dart';
import 'models.dart';
import 'selection.dart' as selection;

/// Builds Xray configs from the BPB settings, mirroring BPB-Worker-Panel's
/// src/cores/xray (configs.ts, outbounds.ts, dns.ts, routing.ts) but with a
/// TUN inbound for the Android VPN and VLESS as the only protocol.
///
/// The facade: it fixes what a build reads (an [XrayContext]) and hands it to `builds/`.
class XrayConfigBuilder {
  static const httpsPorts = c.httpsPorts;
  static const probeUrl = c.probeUrl;
  static const connectivityUrl = c.connectivityUrl;
  static final fakeSniServers = c.fakeSniServers;
  static const localProxyPort = c.localProxyPort;
  static const exitUpstreamPort = c.exitUpstreamPort;
  static const exitPort = c.exitPort;
  static const sshPort = c.sshPort;
  static const exitDnsPort = c.exitDnsPort;

  final Profile profile;
  final DeviceSettings device;

  /// The worker to connect to and its VLESS UUID; null for WARP / Serverless only.
  final ActiveWorker? worker;
  final String? uuid;
  final List<String> defaultPrivateDnsServers;
  final HostResolver resolver;
  final Random _random;
  final bool isWindows;
  final bool isMacOS;

  XrayConfigBuilder(
    this.profile,
    this.device, {
    this.worker,
    this.uuid,
    this.defaultPrivateDnsServers = const [],
    this.isWindows = false,
    this.isMacOS = false,
    HostResolver? resolver,
    Random? random,
  }) : resolver = resolver ?? systemResolve,
       _random = random ?? Random();

  /// The settings and the connection type's exit, as a build reads them.
  XrayContext _context(
    ConnectionMode mode, {
    ExitNode exit = ExitNode.worker,
    bool exitType = false,
  }) => XrayContext(
    profile: profile,
    device: device,
    worker: worker,
    uuid: uuid,
    defaultPrivateDnsServers: defaultPrivateDnsServers,
    resolver: resolver,
    random: _random,
    mode: mode,
    isWindows: isWindows,
    isMacOS: isMacOS,
    exit: exit,
    exitType: exitType,
  );

  /// Serverless, SSH SOCKS, or a Best Ping balancer over every worker address/port (or WARP
  /// endpoint). [variant] picks Worker's and WARP's config.
  Future<XrayBuild> build(
    ConnectionMode mode, {
    ConnectionVariant variant = ConnectionVariant.normal,
  }) => buildConnection(
    _context(
      mode,
      exit: exitFor(mode, device, profile.chains),
      exitType: mode == ConnectionMode.psiphon || mode == ConnectionMode.tor,
    ),
    variant,
  );

  /// The scanner VLESS outbound uses the same domain as Best Ping.
  String scannerDomain({required bool masque}) =>
      scanner.scannerDomain(_context(ConnectionMode.worker), masque: masque);

  /// Builds the real outbound used by the scanner; the native bridge replaces its address.
  Map<String, dynamic> scannerOutbound({
    required String protocol,
    required String mode,
    required String domain,
    required int port,
  }) => scanner.scannerOutbound(
    _context(ConnectionMode.worker),
    protocol: protocol,
    mode: mode,
    domain: domain,
    port: port,
  );

  /// The exit node used with [mode] (chosen per connection type); see `selection.dart`.
  static ExitNode exitFor(
    ConnectionMode mode,
    DeviceSettings device,
    List<ChainProxy> chains,
  ) => selection.exitFor(mode, device, chains);

  static List<ChainProxy> chainsFor(
    ConnectionMode mode,
    List<ChainProxy> chains,
  ) => selection.chainsFor(mode, chains);

  static ChainProxy? chainFor(
    ConnectionMode mode,
    DeviceSettings device,
    List<ChainProxy> chains,
  ) => selection.chainFor(mode, device, chains);

  static Map<String, dynamic>? psiphonConfigFor(
    ConnectionMode mode,
    DeviceSettings device,
  ) => selection.psiphonConfigFor(mode, device);

  static MasqueVariant masqueVariantOf(DeviceSettings device) =>
      selection.masqueVariantOf(device);

  static ServerlessMode serverlessModeOf(DeviceSettings device) =>
      selection.serverlessModeOf(device);

  /// Exit name shown in the notification.
  static String exitLabel(ExitNode node) => selection.exitLabel(node);

  /// Resolves [host] with the system resolver; returns an empty list on failure.
  static Future<List<String>> systemResolve(
    String host, {
    required bool ipv6,
  }) => resolveWithSystem(host, ipv6: ipv6);
}
