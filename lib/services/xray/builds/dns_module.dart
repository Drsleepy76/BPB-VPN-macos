import '../../../models/settings.dart' show SelectedDnsServer;
import '../context.dart';
import '../dns.dart' as dns;
import '../geo_assets.dart';
import '../models.dart';
import '../resolver.dart';
import '../util.dart';
import 'constants.dart';

/// The dns object. Serverless: always the system's resolver ("localhost", outside Xray's
/// routing); [outboundAddrs] are the outbounds' own addresses, resolved with the local DNS;
/// [domainToStaticIPs] is resolved here and pinned in hosts.
Future<dns.Dns> buildDns(
  XrayContext ctx, {
  required List<GeoAsset> geo,
  required List<String> outboundAddrs,
  String? domainToStaticIPs,
}) async {
  final isServerlessPacket = ctx.isSlPacket;
  final isServerlessDns = ctx.isSlDns;
  final general = ctx.general;
  final ipv6 = general.enableIpv6;
  final generalRemoteDns = general.remoteDns;
  final remoteDns = switch (ctx.mode) {
    ConnectionMode.warp || ConnectionMode.masque => generalRemoteDns,
    _ => 'tcp://$generalRemoteDns',
  };
  final localDNS = general.localDns;
  final hosts = <String, Object>{};
  final servers = <dns.Server>[];
  final fakeDnsDomains = <String>[];

  /// Serverless's DoH servers and their hosts entries (Cloudflare's: a domain, resolved with
  /// the local DNS).
  final serverlessPacketDoh = {
    'dns.google': Resolver.byId('google').bootstraps.v4,
    'cloudflare-dns.com': ['cloudflare.com'],
  };

  if (domainToStaticIPs != null) {
    final ips = await ctx.resolver(domainToStaticIPs, ipv6: ipv6);
    if (ips.isNotEmpty) hosts[domainToStaticIPs] = ips;
  }

  final skipFallback = !isServerlessPacket;
  if (isServerlessPacket) {
    serverlessPacketDoh.forEach((host, ips) {
      hosts[host] = ips;
      servers.add(
        dns.Server(Resolver.doh(host).address('doh'), tag: 'remote-dns'),
      );
    });
  }

  final unknownHosts = <String>[];
  if (isServerlessDns) {
    final dnsSettings = ctx.serverless.dnsSettings;
    final selectedServers = dnsSettings.servers.isEmpty
        ? ctx.defaultPrivateDnsServers
              .map((address) => SelectedDnsServer(addresses: [address]))
              .toList()
        : dnsSettings.servers;

    for (final selectedServer in selectedServers) {
      final bootstraps = Resolver.usable(selectedServer.bootstraps, ipv6: ipv6);
      for (final address in Resolver.usable(
        selectedServer.addresses,
        ipv6: ipv6,
      )) {
        final host = Resolver.hostOf(address);
        final server = Resolver.toXray(address, direct: true);

        if (isDomain(host)) {
          if (bootstraps.isNotEmpty) {
            hosts[host] = bootstraps;
          } else {
            unknownHosts.add(host);
          }
        }
        servers.add(dns.Server(server));
      }
    }

    if (dnsSettings.fakeSniServers) {
      fakeSniServers.forEach((name, config) {
        final address = config.address;
        servers.add(dns.Server('h2c://$address/dns-query', tag: '$name-dns'));
        hosts['$name.bootstraps'] = Resolver.usable(
          config.bootstraps,
          ipv6: ipv6,
        );
      });
    }
  }

  if (!isServerlessPacket && !isServerlessDns) {
    servers.add(dns.Server(remoteDns, tag: 'remote-dns'));
    if (ctx.isExitProcess) {
      servers.add(dns.Server('127.0.0.1', port: exitDnsPort, tag: 'exit-dns'));
    }
  }

  final routing = ctx.profile.routing;

  for (final g in geo.where((g) => g.isBlock)) {
    hosts[g.geosite] = '#3';
  }
  for (final d in routing.block.domains) {
    hosts['domain:$d'] = '#3';
  }

  for (final g in geo.where(
    (g) => !g.isBlock && g.geoip != null && g.dns == GeoDns.local,
  )) {
    servers.add(
      dns.Server(
        localDNS,
        domains: [g.geosite],
        expectIPs: [g.geoip!],
        skipFallback: skipFallback,
      ),
    );
    fakeDnsDomains.add(g.geosite);
  }

  final bypassDomains = [
    ...geo
        .where((g) => !g.isBlock && g.geoip == null && g.dns == GeoDns.local)
        .map((g) => g.geosite),
    ...routing.bypass.domains.map((d) => 'domain:$d'),
    ...outboundAddrs.where(isDomain).map((d) => 'full:$d'),
    ...unknownHosts.map((d) => 'full:$d'),
  ];

  if (ctx.antiSanction) {
    final sanctionDomains = [
      ...geo
          .where((g) => !g.isBlock && g.dns == GeoDns.antiSanction)
          .map((g) => g.geosite),
      ...routing.sanctionBypass.domains.map((d) => 'domain:$d'),
    ];

    if (sanctionDomains.isNotEmpty) {
      final antiSanction = general.antiSanctionDns;
      servers.add(
        dns.Server(
          Resolver.toXray(antiSanction, direct: false),
          domains: sanctionDomains,
          skipFallback: skipFallback,
          finalQuery: true,
        ),
      );
      // A DoH domain is resolved with the local DNS (BPB's buildDNS).
      final host = Resolver.hostOf(antiSanction);
      if (isDomain(host)) bypassDomains.add('full:$host');
    }
  }

  if (isServerlessPacket) {
    for (final h
        in serverlessPacketDoh.values.expand((ips) => ips).where(isDomain)) {
      bypassDomains.add('full:$h');
    }
  }

  if (bypassDomains.isNotEmpty) {
    servers.add(
      dns.Server(localDNS, domains: bypassDomains, skipFallback: skipFallback),
    );
    fakeDnsDomains.addAll(bypassDomains);
  }

  if (general.enableFakeDns || isServerlessPacket) {
    servers.insert(
      0,
      fakeDnsDomains.isEmpty
          ? const dns.Server('fakedns')
          : dns.Server('fakedns', domains: fakeDnsDomains, skipFallback: false),
    );
  }

  return dns.Dns(
    hosts: hosts,
    servers: servers,
    queryStrategy: ctx.isWarp && !ipv6 ? 'UseIPv4' : 'UseSystem',
    enableParallelQuery: isServerlessPacket || isServerlessDns,
    tag: 'dns',
  );
}
