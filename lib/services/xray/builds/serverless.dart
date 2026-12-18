import '../config.dart';
import '../context.dart';
import '../dns.dart' as dns;
import '../inbounds.dart' as inbound;
import '../models.dart';
import '../outbounds.dart' as outbound;
import '../routing.dart';
import '../stream.dart';
import 'assemble.dart';
import 'constants.dart';
import 'geo.dart';
import 'masks.dart';
import 'routing_rules.dart';

/// A freedom outbound with Serverless's settings: [isFragment] fragments TCP, [isUdpNoise] adds
/// UDP noise, [happyEyeBalls] dials with happy eyeballs using [domainStrategy] (fragment alone
/// dials UseIP).
outbound.Freedom _freedom(
  XrayContext ctx,
  String tag, {
  bool isFragment = false,
  bool isUdpNoise = false,
  bool happyEyeBalls = false,
  String domainStrategy = 'UseIP',
}) {
  final s = ctx.serverless;
  return outbound.Freedom(
    tag: tag,
    streamSettings: StreamSettings(
      sockopt: happyEyeBalls || isFragment
          ? Sockopt(
              domainStrategy: happyEyeBalls ? domainStrategy : 'UseIP',
              happyEyeballs: HappyEyeballs(
                prioritizeIPv6: ctx.general.preferIpv6,
              ),
            )
          : null,
      finalmask: isFragment || isUdpNoise
          ? FinalMask(
              tcp: isFragment ? fragmentMasks(s.fragments) : null,
              udp: isUdpNoise
                  ? [noiseMask(s.udpNoises, s.udpNoiseReset)]
                  : null,
            )
          : null,
    ),
  );
}

/// Serverless packet mode: Xray fragments the TCP and noises the UDP itself, with fake DNS.
Future<XrayBuild> buildServerlessPacket(XrayContext ctx) => assemble(
  ctx,
  outbounds: [_freedom(ctx, 'proxy', isFragment: true, isUdpNoise: true)],
  isBalancer: false,
  outboundAddrs: const [],
);

/// Serverless DNS mode: the system's resolvers, optionally wrapped in the fake-SNI DoH servers
/// ([fakeSniServers]) through a TLS-wrapping freedom outbound each.
Future<XrayBuild> buildServerlessDns(XrayContext ctx) {
  final proxy = _freedom(
    ctx,
    'proxy',
    happyEyeBalls: true,
    domainStrategy: 'ForceIP',
  );

  final tlsWrappers = <outbound.Outbound>[];
  if (ctx.serverless.dnsSettings.fakeSniServers) {
    fakeSniServers.forEach((name, config) {
      tlsWrappers.add(
        outbound.Freedom(
          tag: 'tls-wrapper-$name',
          redirect: '$name.bootstraps:443',
          streamSettings: StreamSettings(
            security: Tls(
              serverName: 'www.google.com',
              alpn: ['h2'],
              fingerprint: 'chrome',
              verifyPeerCertByName: config.sni,
            ),
            sockopt: Sockopt(
              domainStrategy: 'ForceIP',
              happyEyeballs: HappyEyeballs(
                prioritizeIPv6: ctx.general.preferIpv6,
              ),
            ),
          ),
        ),
      );
    });
  }

  return assemble(
    ctx,
    outbounds: [proxy, ...tlsWrappers],
    isBalancer: false,
    outboundAddrs: const [],
  );
}

// Domain Fronting: the app decrypts the TLS of the fronted sites itself (tunnel inbounds with the
// bpb-cert certificate), then repacks it to the CDN with another SNI.

/// Decrypts HTTP/1.1 (googlevideo); [_h211Tag] HTTP/2 and HTTP/1.1 (everything else).
const _h11Tag = 'tls-decrypt-h11';
const _h211Tag = 'tls-decrypt-h211';
const _h11Port = 11666;
const _h211Port = 11777;

const _fakeDnsHost = 'github.githubassets.com';
const _cfH2c = 'cf-dns';
const _googleH2c = 'google-dns';
const _mitm = 'fromMitM';

const _googlevideo = 'domain:googlevideo.com';
const _fastlyDomains = [
  'geosite:fastly',
  'geosite:reddit',
  'geosite:cnn',
  'domain:buzzfeed.com',
];

const _certificates = [
  Certificate(
    usage: 'issue',
    certificateFile: 'bpb-cert.crt',
    keyFile: 'bpb-cert.key',
  ),
];

/// Dials the way every outbound of this config does.
const _sockopt = Sockopt(
  domainStrategy: 'ForceIP',
  happyEyeballs: HappyEyeballs(
    prioritizeIPv6: false,
    tryDelayMs: 300,
    maxConcurrentTry: 20,
  ),
);

/// freedom, under the `direct` name this config has always used.
outbound.Freedom _direct(
  String tag, {
  String? redirect,
  StreamSettings? streamSettings,
}) => outbound.Freedom(
  tag: tag,
  redirect: redirect,
  streamSettings: streamSettings,
  direct: true,
);

/// The connection's TLS to the fronted sites is repacked with another SNI, verified against the
/// certificate the real server sent (`fromMitM`). [redirect] sends it to a host that is
/// pinned in dns.hosts instead of the original destination.
outbound.Freedom _repack(
  String tag, {
  required String serverName,
  String? redirect,
  String verifyName = _mitm,
  String alpn = _mitm,
}) => _direct(
  tag,
  redirect: redirect,
  streamSettings: StreamSettings(
    security: Tls(
      serverName: serverName,
      verifyPeerCertByName: verifyName,
      alpn: [alpn],
      fingerprint: 'chrome',
    ),
    sockopt: _sockopt,
  ),
);

Future<XrayBuild> buildDomainFronting(XrayContext ctx) async {
  final exit = ctx.chainedExit;
  // Rules and inbounds that only the exit's own connections use, when there's an exit.
  final exitOnly = exit ? [ctx.exitInbound] : null;
  final geo = geoAssetsFor(ctx);
  final routing = ctx.profile.routing;

  final blockDomain = [
    ...geo.where((g) => g.isBlock).map((g) => g.geosite),
    ...routing.block.domains.map((d) => 'domain:$d'),
  ];
  final blockIp = [
    ...geo.where((g) => g.isBlock && g.geoip != null).map((g) => g.geoip!),
    ...routing.block.ips,
  ];
  final bypassDomain = routing.bypass.domains.map((d) => 'domain:$d').toList();
  final totalBypass = [
    ...geo.where((g) => !g.isBlock).map((g) => g.geosite),
    ...bypassDomain,
  ];
  final bypassIp = [
    ...geo.where((g) => !g.isBlock && g.geoip != null).map((g) => g.geoip!),
    ...routing.bypass.ips,
  ];

  final dnsDomains = ['full:$_fakeDnsHost', ...bypassDomain];
  final hasFakeDns = ctx.general.enableFakeDns;

  // The VPN device, then (with an exit) the app's local proxy; the fronting config's own mixed
  // inbound is the app's local proxy, or with an exit the exit process's inbound.
  final destOverride = ['http', 'tls', 'quic', if (hasFakeDns) 'fakedns'];
  final local = localInbounds(
    ctx,
    inbound.Sniffing(destOverride: destOverride),
  );
  final tun = local.length > 1 ? local.first : null;
  final inbounds = <inbound.Inbound>[
    ?tun,
    inbound.Mixed(
      tag: exit ? ctx.exitInbound : 'mixed-in',
      port: exit ? exitUpstreamPort : localProxyPort,
      omitDefaultAuth: true,
      sniffing: inbound.Sniffing(destOverride: destOverride, routeOnly: true),
    ),
    if (!exit)
      inbound.Tunnel(
        tag: _h11Tag,
        port: _h11Port,
        rewritePort: 443,
        alpn: ['http/1.1'],
        certificates: _certificates,
      ),
    inbound.Tunnel(
      tag: _h211Tag,
      port: _h211Port,
      rewritePort: 443,
      alpn: ['h2', 'http/1.1'],
      certificates: _certificates,
    ),
  ];
  if (exit) inbounds.insert(1, local.last);

  final outbounds = <outbound.Outbound>[
    const outbound.Blackhole(tag: 'block', block: true),
    if (exit) ...[
      outbound.Socks(tag: 'exit', address: '127.0.0.1', port: exitPort),
      outbound.Dns(
        tag: 'dns-out-exit',
        rewriteNetwork: 'udp',
        rewriteAddress: '127.0.0.1',
        rewritePort: exitDnsPort,
        rules: [
          if (blockDomain.isNotEmpty)
            outbound.DnsRule('drop', domain: blockDomain),
          if (totalBypass.isNotEmpty)
            outbound.DnsRule('hijack', domain: totalBypass),
          const outbound.DnsRule('direct'),
        ],
      ),
    ],
    _direct('direct'),
    if (!exit) _direct('redirect-out-h11', redirect: '127.0.0.1:$_h11Port'),
    _direct('redirect-out-h211', redirect: '127.0.0.1:$_h211Port'),
    _repack(
      'tls-repack-cf-dns',
      serverName: 'www.google.com',
      redirect: 'dns.redirect.cf:443',
      verifyName: fakeSniServers['cloudflare']!.sni,
      alpn: 'h2',
    ),
    _repack(
      'tls-repack-google-dns',
      serverName: 'www.google.com',
      redirect: 'dns.redirect.google:443',
      verifyName: fakeSniServers['google']!.sni,
      alpn: 'h2',
    ),
    if (!exit)
      _repack(
        'tls-repack-google',
        serverName: 'www.google.com',
        verifyName: 'fromMitM,www.google.com',
      ),
    _repack(
      'tls-repack-fastly',
      serverName: _fakeDnsHost,
      verifyName: 'fromMitM,github.githubassets.com',
      redirect: 'github.githubassets.com:443',
    ),
    if (!exit)
      _repack(
        'tls-repack-meta',
        serverName: 'www.microsoft.com',
        verifyName: 'fromMitM,www.microsoft.com',
      ),
    outbound.Dns(
      tag: 'dns-out',
      rules: [
        if (!exit && blockDomain.isNotEmpty)
          outbound.DnsRule('drop', domain: blockDomain),
        const outbound.DnsRule('hijack'),
      ],
    ),
  ];

  final rules = <Rule>[
    ?windowsProcessBypassRule(ctx),
    Rule(inboundTag: exitOnly, port: 53, outboundTag: 'dns-out'),
    const Rule(inboundTag: [_cfH2c], outboundTag: 'tls-repack-cf-dns'),
    const Rule(inboundTag: [_googleH2c], outboundTag: 'tls-repack-google-dns'),
    if (blockDomain.isNotEmpty && !exit)
      Rule(domain: blockDomain, outboundTag: 'block'),
    if (!exit)
      Rule(domain: ['geosite:private', ...totalBypass], outboundTag: 'direct'),
    if (!exit) Rule(inboundTag: [_h11Tag], outboundTag: 'tls-repack-google'),
    if (!exit)
      Rule(
        inboundTag: [_h211Tag],
        domain: ['geosite:google'],
        outboundTag: 'tls-repack-google',
      ),
    Rule(
      inboundTag: [_h211Tag],
      domain: !exit ? _fastlyDomains : null,
      outboundTag: 'tls-repack-fastly',
    ),
    if (!exit)
      Rule(
        inboundTag: [_h211Tag],
        domain: ['geosite:meta'],
        outboundTag: 'tls-repack-meta',
      ),
    if (!exit)
      Rule(
        inboundTag: [_h211Tag],
        ip: ['geoip:fastly'],
        outboundTag: 'tls-repack-fastly',
      ),
    if (!exit) Rule(inboundTag: [_h211Tag], outboundTag: 'block'),
    if (!exit)
      Rule(
        inboundTag: exitOnly,
        network: 'tcp',
        port: 443,
        domain: [_googlevideo],
        outboundTag: 'redirect-out-h11',
      ),
    Rule(
      inboundTag: exitOnly,
      network: 'tcp',
      port: 443,
      domain: [
        if (!exit) 'geosite:google',
        if (!exit) 'geosite:meta',
        ..._fastlyDomains,
      ],
      outboundTag: 'redirect-out-h211',
    ),
    Rule(
      inboundTag: exitOnly,
      ip: [
        '10.10.34.0/24',
        '2001:4188:2:600:10:10:34:0/112',
        if (!exit) ...blockIp,
      ],
      outboundTag: 'block',
    ),
    if (!exit) Rule(ip: ['geoip:private', ...bypassIp], outboundTag: 'direct'),
    Rule(
      inboundTag: exitOnly,
      network: 'tcp',
      port: 443,
      ip: ['geoip:fastly'],
      outboundTag: 'redirect-out-h211',
    ),
    Rule(
      inboundTag: exitOnly,
      ip: ['0.0.0.0/0', '::/0'],
      outboundTag: 'direct',
    ),
    // Rule(inboundTag: exitOnly, port: '0-65535', outboundTag: 'block'),
    // With an exit, the app's regular rules take everything else, through the exit.
    if (exit)
      ...buildRoutingRules(
        ctx,
        geo: geo,
        isBalancer: false,
        dnsOutbound: 'dns-out-exit',
        // The bypass rule was already added at the front of this same list.
        includeProcessBypass: false,
      ),
  ];

  final config = Config(
    log: const Log('warning', dnsLog: false),
    dns: dns.Dns(
      hosts: {
        'dns.redirect.cf': fakeSniServers['cloudflare']!.bootstraps,
        'dns.redirect.google': fakeSniServers['google']!.bootstraps,
      },
      servers: [
        if (hasFakeDns)
          dns.Server('fakedns', tag: 'fake-dns', domains: dnsDomains),
        const dns.Server('h2c://1.1.1.1/dns-query', tag: _cfH2c),
        const dns.Server('h2c://8.8.8.8/dns-query', tag: _googleH2c),
        dns.Server(
          'localhost',
          tag: 'local-dns',
          domains: dnsDomains,
          skipFallback: true,
        ),
        for (final g in geo.where((g) => !g.isBlock))
          dns.Server(
            'localhost',
            domains: [g.geosite],
            expectIPs: g.geoip != null ? [g.geoip!] : null,
            skipFallback: true,
          ),
      ],
      queryStrategy: 'UseSystem',
      // enableParallelQuery: true,
      serveStale: true,
    ),
    inbounds: inbounds,
    outbounds: outbounds,
    routing: Routing(domainStrategy: 'IPIfNonMatch', rules: rules),
    policy: const Policy(levels: {0: Level(handshake: 8)}),
  );
  final probeOutbound = exit ? 'exit' : 'direct';
  return XrayBuild(config.toJson(), probeOutboundTag: probeOutbound);
}
