import '../../../models/settings.dart' show ActiveWorker;
import '../context.dart';
import '../stream.dart';
import '../models.dart';
import '../outbounds.dart' as outbound;
import '../util.dart';
import 'assemble.dart';
import 'masks.dart';

/// One VLESS outbound to the worker over WebSocket + TLS. [address] is where it connects (the
/// worker's domain, a clean IP or a custom CDN's address), [domain] the worker's host.
outbound.Vless vlessOutboundFor(
  XrayContext ctx,
  String tag,
  String address,
  int port,
  String domain,
  bool isFragment,
) {
  final vless = ctx.vless;
  final cdn = vless.customCdn;
  final isCustomCdn = cdn.enabled && cdn.addresses.contains(address);
  final host = isCustomCdn ? (cdn.host ?? domain) : domain;
  final sni = isCustomCdn
      ? (cdn.sni ?? domain)
      : randomizeCase(ctx.random, domain);
  final enableEch = vless.ech.enabled && !isFragment;
  final isDomainAddress = isDomain(address);
  return outbound.Vless(
    tag: tag,
    address: address,
    port: port,
    id: ctx.uuid,
    streamSettings: StreamSettings(
      network: Ws(host: host, path: '/?ed=2560'),
      security: Tls(
        serverName: sni,
        fingerprint: vless.tlsFingerprint,
        alpn: ['http/1.1'],
        cipherSuites: vless.tlsFingerprint == 'unsafe'
            ? unsafeCipherSuites
            : null,
        echConfigList: enableEch ? echConfigListFor(vless.ech.dns) : null,
        echSockopt: enableEch ? const Sockopt(dialerProxy: 'direct') : null,
      ),
      sockopt: isDomainAddress
          ? Sockopt(
              domainStrategy: 'UseIP',
              tcpFastOpen: vless.enableTcpFastOpen,
              happyEyeballs: HappyEyeballs(
                prioritizeIPv6: ctx.general.preferIpv6,
              ),
            )
          : null,
      finalmask: isFragment
          ? FinalMask(tcp: fragmentMasks(ctx.profile.fragments))
          : null,
    ),
  );
}

/// One outbound to the worker's custom domain, else its workers.dev / pages.dev host
/// (address = Host = SNI), on 443. The app's WebView opens its WebSocket (Xray's browser dialer,
/// see BrowserDialer.kt), so the browser does the TLS and Xray's TLS settings would be ignored:
/// none are set beyond the SNI.
Future<XrayBuild> buildVlessBrowserDialer(
  XrayContext ctx,
  ActiveWorker worker,
  List<outbound.Outbound> chain,
) {
  final host = worker.customDomain ?? worker.host;
  final proxy = outbound.Vless(
    tag: 'proxy',
    address: host,
    port: 443,
    id: ctx.uuid,
    streamSettings: StreamSettings(
      network: Ws(host: host, path: '/?ed=2560'),
      security: Tls(serverName: host, alpn: ['http/1.1']),
      sockopt: Sockopt(
        domainStrategy: 'UseIP',
        tcpFastOpen: ctx.vless.enableTcpFastOpen,
        happyEyeballs: HappyEyeballs(prioritizeIPv6: ctx.general.preferIpv6),
      ),
    ),
  );
  return assemble(
    ctx,
    outbounds: [...chain, proxy],
    isBalancer: false,
    outboundAddrs: const [],
  );
}

/// The port of the core's SNI spoofing forwarder (see core/snispoof).
const _sniSpoofPort = 10443;

/// One outbound to the forwarder, which connects to the configured `connect` endpoint and
/// sends a fake ClientHello ahead of Xray's.
Future<XrayBuild> buildVlessSniSpoof(
  XrayContext ctx,
  ActiveWorker worker,
  List<outbound.Outbound> chain,
) async {
  final vless = ctx.vless;
  final spoof = vless.sniSpoof;
  final host = worker.customDomain ?? worker.host;
  final fragment = spoof.fragment;
  final proxy = outbound.Vless(
    tag: 'proxy',
    address: '127.0.0.1',
    port: _sniSpoofPort,
    id: ctx.uuid,
    streamSettings: StreamSettings(
      network: Ws(host: host, path: '/?ed=2560'),
      security: Tls(
        serverName: host,
        fingerprint: vless.tlsFingerprint,
        alpn: ['http/1.1'],
        cipherSuites: vless.tlsFingerprint == 'unsafe'
            ? unsafeCipherSuites
            : null,
      ),
      finalmask: fragment == null
          ? null
          : FinalMask(tcp: fragmentMasks([fragment])),
    ),
  );
  final build = await assemble(
    ctx,
    outbounds: [...chain, proxy],
    isBalancer: false,
    outboundAddrs: const [],
  );
  return XrayBuild(
    build.config,
    probeOutboundTag: build.probeOutboundTag,
    sniSpoof: {
      'listen': '127.0.0.1:$_sniSpoofPort',
      'connect': spoof.connect,
      'sni': spoof.fakeSni,
      'method': spoof.method,
    },
  );
}

/// A balancer over every worker address / port pair (Best Ping).
Future<XrayBuild> buildVlessBestPing(
  XrayContext ctx,
  ActiveWorker worker,
  bool isFragment,
  List<outbound.Outbound> chain,
) {
  final vless = ctx.vless;
  final proxies = <outbound.Outbound>[];
  var index = 1;

  final domain = worker.customDomain ?? worker.host;
  final addresses = vlessAddresses(ctx, domain, isFragment);
  final ports = vless.ports;
  final upstream = isFragment ? null : _upstream(ctx);

  if (upstream != null) {
    addresses.add(upstream.host);
    ports.add(upstream.port);
  }

  for (final port in ports) {
    for (final address in addresses) {
      if ((port == upstream?.port) ^ (address == upstream?.host)) continue;
      proxies.add(
        vlessOutboundFor(
          ctx,
          'proxy-$index',
          address,
          port,
          domain,
          isFragment,
        ),
      );
      index++;
    }
  }

  if (proxies.isEmpty) {
    throw StateError(
      'No usable ports. Enable at least one TLS port in settings.',
    );
  }

  return assemble(
    ctx,
    outbounds: [...chain, ...proxies],
    isBalancer: true,
    // BPB's: the second address when there is one.
    balancerFallback: proxies.length > 1 ? 'proxy-2' : 'proxy-1',
    outboundAddrs: addresses,
  );
}

/// The worker's domain, then the clean IPs and the custom CDN's addresses (not with fragment).
List<String> vlessAddresses(XrayContext ctx, String domain, bool isFragment) =>
    {
      domain,
      ...ctx.vless.cleanIps.where(ctx.allowedAddress),
      if (!isFragment && ctx.vless.customCdn.enabled)
        ...ctx.vless.customCdn.addresses,
    }.toList();

/// BPB's Upstream Proxy: a TLS TCP relay (host:port) in front of Cloudflare. Not used with
/// fragment.
({String host, int port})? _upstream(XrayContext ctx) {
  final match = RegExp(r'^(?:\[([^\]]+)\]|([^:]+)):(\d{1,5})$')
      .firstMatch(ctx.vless.upstreamProxy ?? '');
  if (match == null) return null;
  // Bare IPv6 in the outbound's address (Xray reads it either way).
  final host = match.group(1) ?? match.group(2)!;
  return (host: host, port: int.parse(match.group(3)!));
}
