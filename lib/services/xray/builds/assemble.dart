import 'package:bpb/services/xray/stream.dart';

import '../config.dart';
import '../context.dart';
import '../inbounds.dart' as inbound;
import '../models.dart';
import '../outbounds.dart' as outbound;
import '../routing.dart';
import 'constants.dart';
import 'dns_module.dart';
import 'geo.dart';
import 'routing_rules.dart';

/// The whole config around a build's [outbounds]: the app's inbounds, dns, the direct / block /
/// dns outbounds, routing and, with [isBalancer], a leastPing balancer over the `proxy` outbounds
/// with the burst observatory that feeds it.
Future<XrayBuild> assemble(
  XrayContext ctx, {
  required List<outbound.Outbound> outbounds,
  required bool isBalancer,
  String balancerFallback = 'proxy-1',
  required List<String> outboundAddrs,
  String? domainToStaticIPs,
}) async {
  final geo = geoAssetsFor(ctx);
  final isServerlessPacket = ctx.isSlPacket;
  final isServerlessDns = ctx.isSlDns;
  final sniffQuic = isServerlessPacket || isServerlessDns;
  final sniffFakeDns = isServerlessPacket || ctx.general.enableFakeDns;
  final sniffing = inbound.Sniffing(
    destOverride: [
      'http',
      'tls',
      if (sniffQuic) 'quic',
      if (sniffFakeDns) 'fakedns',
    ],
  );

  final config = Config(
    log: Log(ctx.device.logLevel),
    dns: await buildDns(
      ctx,
      geo: geo,
      outboundAddrs: outboundAddrs,
      domainToStaticIPs: domainToStaticIPs,
    ),
    inbounds: [
      ...localInbounds(ctx, sniffing),
      if (ctx.chainedExit)
        inbound.Mixed(
          tag: ctx.exitInbound,
          listen: '127.0.0.1',
          port: exitUpstreamPort,
          ip: '127.0.0.1',
        ),
    ],
    outbounds: [
      ...outbounds,
      outbound.Dns(tag: 'dns-out', rules: [outbound.DnsRule('hijack')]),
      if (ctx.chainedExit)
        outbound.Socks(tag: 'exit', address: '127.0.0.1', port: exitPort),
      const outbound.Freedom(tag: 'direct'),
      if (ctx.antiSanction)
        const outbound.Freedom(
          tag: 'direct-sanction',
          streamSettings: StreamSettings(
            sockopt: Sockopt(
              domainStrategy: 'ForceIP',
              happyEyeballs: HappyEyeballs(),
            ),
          ),
        ),
      const outbound.Blackhole(tag: 'block', responseType: 'http'),
    ],
    routing: Routing(
      domainStrategy: ctx.profile.routing.domainStrategy.xray,
      rules: buildRoutingRules(
        ctx,
        geo: geo,
        isBalancer: isBalancer,
        dnsOutbound: 'dns-out',
      ),
      balancers: isBalancer
          ? [
              Balancer(
                tag: 'all-proxies',
                selector: 'proxy',
                fallbackTag: balancerFallback,
              ),
            ]
          : null,
    ),
    burstObservatory: isBalancer
        ? BurstObservatory(
            subjectSelector: 'proxy',
            pingConfig: PingConfig(
              destination: probeUrl,
              connectivity: connectivityUrl,
              interval: ctx.testSpeedInterval,
              sampling: probeSamples,
            ),
          )
        : null,
    policy: const Policy(levels: {0: Level(handshake: 15)}),
  );
  return XrayBuild(config.toJson());
}

/// The VPN device (not in proxy mode) and the local SOCKS/HTTP proxy, sniffing with [sniffing].
List<inbound.Inbound> localInbounds(
  XrayContext ctx,
  inbound.Sniffing sniffing,
) {
  final device = ctx.device;
  final auth = device.lanAuth;
  return [
    // Proxy mode has no VPN device: only the mixed inbound below.
    if (ctx.isVpnMode)
      inbound.Tun(
        tag: 'tun-in',
        // Xray derives the Wintun device instance GUID from the adapter name, so
        // a fixed Windows name would keep reusing the same possibly stale device.
        name: ctx.isWindows ? _windowsTunName(ctx) : 'bpb',
        mtu: ctx.isWindows ? 1500 : device.mtu,
        sniffing: ctx.isWindows
            ? const inbound.Sniffing(destOverride: ['http', 'tls'])
            : sniffing,
        gateway: ctx.isWindows ? const ['10.0.0.1/16'] : const [],
        dns: ctx.isWindows ? const ['1.1.1.1'] : const [],
        autoSystemRoutingTable: ctx.isWindows ? const ['0.0.0.0/0'] : const [],
        autoSystemWfpBlockLeak: ctx.isWindows
            ? const ['allexceptlan']
            : const [],
        autoOutboundsInterface: ctx.isWindows ? 'auto' : null,
      ),
    inbound.Mixed(
      // Lets the app reach its own worker API through the tunnel.
      tag: 'mixed-in',
      listen: device.lanSharing ? '0.0.0.0' : '127.0.0.1',
      port: localProxyPort,
      account: auth == null ? null : (user: auth.user, pass: auth.pass),
      sniffing: sniffing,
    ),
  ];
}

/// A fresh Windows adapter name per build, so Xray's name-derived Wintun device
/// GUID does not reuse a stale or failed device instance.
String _windowsTunName(XrayContext ctx) =>
    'bpb-${ctx.random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')}';
