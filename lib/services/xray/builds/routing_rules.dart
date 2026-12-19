import 'dart:io';

import 'package:bpb/services/xray/models.dart';

import '../../../models/settings.dart' show ExitNode;
import '../context.dart';
import '../geo_assets.dart';
import '../routing.dart';
import 'constants.dart';

/// Windows routes the app's own process around the TUN unless the build disables the bypass.
const _windowsProcessBypassEnabled = bool.fromEnvironment(
  'BPB_WINDOWS_EXPERIMENTAL_PROCESS_BYPASS',
  defaultValue: true,
);

/// Windows: send the app's own process direct before every other rule. WinTun still hijacks
/// dnscache even when the process is bypassed in the system routing table, so Xray must bypass
/// it in routing. Only the TUN (VPN) mode has such traffic; proxy mode has no `tun-in`.
Rule? windowsProcessBypassRule(XrayContext ctx) {
  if (!_windowsProcessBypassEnabled || !ctx.isWindows || !ctx.isVpnMode) {
    return null;
  }
  final directory = Directory(File(Platform.resolvedExecutable).parent.path)
      .resolveSymbolicLinksSync()
      .replaceAll(r'\', '/');
  return Rule(
    inboundTag: const ['tun-in'],
    process: [directory.endsWith('/') ? directory : '$directory/'],
    outboundTag: 'direct',
  );
}

/// The routing rules, in the order Xray applies them.
List<Rule> buildRoutingRules(
  XrayContext ctx, {
  required List<GeoAsset> geo,
  required bool isBalancer,
  required String dnsOutbound,
  bool includeProcessBypass = true,
}) {
  final routing = ctx.profile.routing;
  final isServerlessPacket = ctx.isSlPacket;
  final isServerlessDns = ctx.isSlDns;
  final listenners = ctx.isVpnMode ? ['tun-in', 'mixed-in'] : ['mixed-in'];
  final bypass = includeProcessBypass ? windowsProcessBypassRule(ctx) : null;
  final rules = <Rule>[
    ?bypass,
    Rule(inboundTag: listenners, port: 53, outboundTag: dnsOutbound),
  ];

  final outTag = isBalancer ? 'all-proxies' : 'proxy';
  final inboundTag = ctx.frontedExit ? listenners : null;
  // Through the connection itself: the remote DNS over VLESS / WARP (also with a Psiphon / Tor
  // exit, like BPB with a chain proxy, since the connection is up first), and Psiphon / Tor
  // reaching their servers as an exit (Serverless: with fragment).
  if (!ctx.frontedExit && !isServerlessDns) {
    rules.add(
      Rule(
        inboundTag: [if (ctx.hasExit) ctx.exitInbound, 'remote-dns'],
        outboundTag: isBalancer ? null : outTag,
        balancerTag: isBalancer ? outTag : null,
      ),
    );
  }

  if (isServerlessDns && ctx.hasFakeSniResolver) {
    for (final name in fakeSniServers.keys) {
      rules.add(
        Rule(inboundTag: ['$name-dns'], outboundTag: 'tls-wrapper-$name'),
      );
    }
  }
  // Domain Fronting with an exit: no DNS module tag (its local DNS is localhost, not routed).
  if (!ctx.frontedExit) {
    rules.add(Rule(inboundTag: ['dns'], outboundTag: 'direct'));
  }
  // BitTorrent direct, matched by Xray's sniffers (TCP and uTP, whatever destOverride is), and
  // before the UDP block so its UDP (uTP, DHT) goes direct too.
  if (routing.bypass.isOn('bittorrent')) {
    rules.add(
      Rule(
        protocol: ['bittorrent'],
        outboundTag: 'direct',
        inboundTag: inboundTag,
      ),
    );
  }

  final blockDomains = [
    ...geo.where((g) => g.isBlock).map((g) => g.geosite),
    ...routing.block.domains.map((d) => 'domain:$d'),
  ];
  if (blockDomains.isNotEmpty) {
    rules.add(Rule(domain: blockDomains, outboundTag: 'block'));
  }

  final bypassDomains = [
    'geosite:private',
    ...geo
        .where((g) => !g.isBlock && g.dns != GeoDns.antiSanction)
        .map((g) => g.geosite),
    ...routing.bypass.domains.map((d) => 'domain:$d'),
  ];
  rules.add(
    Rule(domain: bypassDomains, outboundTag: 'direct', inboundTag: inboundTag),
  );

  if (ctx.antiSanction) {
    final sanctionDomains = [
      ...geo.where((g) => g.dns == GeoDns.antiSanction).map((g) => g.geosite),
      ...routing.sanctionBypass.domains.map((d) => 'domain:$d'),
    ];
    if (sanctionDomains.isNotEmpty) {
      rules.add(
        Rule(
          domain: sanctionDomains,
          outboundTag: 'direct-sanction',
          inboundTag: inboundTag,
        ),
      );
    }
  }

  final blockIps = [
    '10.10.34.0/24',
    '2001:4188:2:600:10:10:34:0/112',
    ...geo.where((g) => g.isBlock && g.geoip != null).map((g) => g.geoip!),
    ...routing.block.ips,
  ];
  rules.add(Rule(ip: blockIps, outboundTag: 'block', inboundTag: inboundTag));

  final bypassIps = [
    'geoip:private',
    ...geo.where((g) => !g.isBlock && g.geoip != null).map((g) => g.geoip!),
    ...routing.bypass.ips,
  ];
  rules.add(Rule(ip: bypassIps, outboundTag: 'direct', inboundTag: inboundTag));

  // The worker and Tor only carry TCP (the worker also DNS); refuse other UDP so apps fall
  // back to TCP fast. Psiphon carries UDP (over its udpgw), and the chain proxy is the exit
  // for everything, UDP included.
  final tcpOnly =
      ctx.exit == ExitNode.tor ||
      (!isServerlessPacket &&
          !isServerlessDns &&
          ctx.mode != ConnectionMode.warp &&
          ctx.mode != ConnectionMode.masque &&
          ctx.exit != ExitNode.psiphon &&
          ctx.exit != ExitNode.chain);
  if (tcpOnly) {
    rules.add(
      Rule(network: 'udp', outboundTag: 'block', inboundTag: inboundTag),
    );
  } else if (routing.block.isOn('quic')) {
    rules.add(
      Rule(
        port: 443,
        network: 'udp',
        outboundTag: 'block',
        inboundTag: inboundTag,
      ),
    );
  }

  final domainStrategy = ctx.frontedExit
      ? 'IPIfNonMatch'
      : routing.domainStrategy.xray;
  final network = tcpOnly ? 'tcp' : 'tcp,udp';
  final outbound = ctx.hasExit ? 'exit' : outTag;
  final balanced = isBalancer && !ctx.hasExit;
  // final isDomainFronting = ctx.frontedExit;

  rules.add(
    Rule(
      inboundTag: inboundTag,
      ip: domainStrategy == 'AsIs' ? null : ['0.0.0.0/0', '::/0'],
      network: domainStrategy == 'AsIs' ? network : null,
      outboundTag: balanced ? null : outbound,
      balancerTag: balanced ? outbound : null,
    ),
  );

  return rules;
}
