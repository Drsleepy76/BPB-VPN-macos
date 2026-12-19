/// DNS resolvers: the public ones (the single source for the DNS page, the serverless DNS and
/// the fake SNI servers) and the custom / private ones the user's settings hold. A public
/// entry with every protocol flag false isn't offered on the DNS page: it is only a
/// host -> IPs record ([Resolver.byHost]).
library;

import 'dart:io';

import 'util.dart' show isDomain;

/// IPv4 and IPv6 addresses of a resolver.
class Ips {
  final List<String> v4, v6;
  const Ips({this.v4 = const [], this.v6 = const []});

  /// Splits a flat list of addresses by family.
  factory Ips.of(List<String> all) {
    bool isV6(String ip) =>
        InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv6;
    return Ips(
      v4: all.where((ip) => !isV6(ip)).toList(),
      v6: all.where(isV6).toList(),
    );
  }

  /// Both families, IPv4 first; [ipv6] false leaves the IPv6 ones out.
  List<String> all({bool ipv6 = true}) => [...v4, if (ipv6) ...v6];
}

/// A DNS resolver, as a public list entry, a custom address ([parse]) or a private DoH
/// server ([Resolver.doh]); protocols are 'udp', 'tcp', 'doh' and 'doq'.
class Resolver {
  /// Set for the resolvers code refers to: google, cloudflare, quad9.
  final String? id;
  final String name, desc, host, path;

  /// The resolver's own addresses (UDP / TCP DNS).
  final Ips ips;

  /// The addresses [host] is reached by (DoH / DoQ).
  final Ips bootstraps;
  final bool tcp, udp, doh, doq;

  /// Also offered as a fake SNI DoH server.
  final bool fakeSni;

  const Resolver({
    this.id,
    this.name = '',
    this.desc = '',
    required this.host,
    this.path = '/dns-query',
    this.ips = const Ips(),
    this.bootstraps = const Ips(),
    this.tcp = false,
    this.udp = false,
    this.doh = false,
    this.doq = false,
    this.fakeSni = false,
  });

  /// A DoH server: the private (worker) ones, Serverless Packet's.
  factory Resolver.doh(
    String host, {
    String path = '/dns-query',
    String name = '',
    String desc = '',
  }) => Resolver(host: host, path: path, name: name, desc: desc, doh: true);

  /// Whether the resolver is offered for [protocol].
  bool supports(String protocol) => switch (protocol) {
    'udp' => udp,
    'tcp' => tcp,
    'doh' => doh,
    'doq' => doq,
    _ => false,
  };

  /// The one protocol of a parsed or private resolver; null when it has several.
  String? get protocol {
    final all = [
      if (udp) 'udp',
      if (tcp) 'tcp',
      if (doh) 'doh',
      if (doq) 'doq',
    ];
    return all.length == 1 ? all.single : null;
  }

  /// The address as it's saved and shown: the IP (UDP), tcp://ip, https://host/path or
  /// quic://host.
  String address(String protocol) => switch (protocol) {
    'tcp' => 'tcp://${_bracketed(host)}',
    'doh' => 'https://$host$path',
    'doq' => 'quic://$host',
    _ => host,
  };

  /// The addresses a selection of this resolver saves for [protocol]: one per IP for UDP and
  /// TCP, the one URL for DoH and DoQ.
  List<String> addresses(String protocol) => switch (protocol) {
    'udp' => ips.all(),
    'tcp' => ips.all().map((ip) => 'tcp://${_bracketed(ip)}').toList(),
    'doh' || 'doq' => [address(protocol)],
    _ => const [],
  };

  /// The address earlier versions saved for a public resolver: the default port spelled out.
  String? legacyAddress(String protocol) => switch (protocol) {
    'tcp' => 'tcp://$host:53',
    'doq' => 'quic://$host:853',
    _ => null,
  };

  /// Parses an address: a bare IP (UDP), tcp://IP, https://domain-or-IP/any-path or
  /// quic://domain-or-IP. Explicit ports, credentials, queries, fragments and paths on the
  /// non-DoH schemes are rejected. [bootstraps] are the DoH / DoQ host's IPs.
  static Resolver? parse(String value, {List<String> bootstraps = const []}) {
    final input = value.trim();
    if (input.isEmpty) return null;
    final boots = Ips.of(bootstraps);
    if (_isIp(input)) {
      return Resolver(
        host: input,
        path: '',
        ips: Ips.of([input]),
        bootstraps: boots,
        udp: true,
      );
    }

    final uri = Uri.tryParse(input);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty || uri.hasPort) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    if (!const {'tcp', 'https', 'quic'}.contains(scheme) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (!isDomain(uri.host) && !_isIp(uri.host))) {
      return null;
    }

    switch (scheme) {
      case 'tcp':
        if (!_isIp(uri.host) || uri.path.isNotEmpty) return null;
        return Resolver(
          host: uri.host,
          path: '',
          ips: Ips.of([uri.host]),
          bootstraps: boots,
          tcp: true,
        );
      case 'quic':
        if (uri.path.isNotEmpty) return null;
        return Resolver(host: uri.host, path: '', bootstraps: boots, doq: true);
      default:
        return Resolver(
          host: uri.host,
          path: uri.path,
          bootstraps: boots,
          doh: true,
        );
    }
  }

  /// A saved address as Xray's DNS takes it. [direct]: the server is sent directly, outside
  /// Xray's routing (https+local, tcp+local); otherwise only DoQ is changed, since it only
  /// exists as quic+local.
  static String toXray(String address, {required bool direct}) {
    const local = {
      'quic://': 'quic+local://',
      'https://': 'https+local://',
      'tcp://': 'tcp+local://',
    };
    for (final entry in local.entries) {
      if (address.startsWith(entry.key) && (direct || entry.key == 'quic://')) {
        return '${entry.value}${address.substring(entry.key.length)}';
      }
    }
    return address;
  }

  /// The host of a DNS server: https://host/dns-query, tcp://host:53, a bare IP (IPv6
  /// included) or host:port.
  static String hostOf(String server) {
    if (_isIp(server)) return server;
    final uri = Uri.tryParse(server);
    if (uri != null && uri.hasScheme && uri.host.isNotEmpty) return uri.host;
    return server.split(':').first;
  }

  /// [addresses] (saved addresses or bare IPs) without the IPv6 ones when [ipv6] is off.
  static List<String> usable(List<String> addresses, {required bool ipv6}) {
    if (ipv6) return addresses;
    return addresses
        .where(
          (a) =>
              InternetAddress.tryParse(hostOf(a))?.type !=
              InternetAddressType.IPv6,
        )
        .toList();
  }

  static Resolver byId(String id) =>
      publicResolvers.firstWhere((r) => r.id == id);

  static Resolver? byHost(String host) =>
      publicResolvers.where((r) => r.host == host).firstOrNull;

  static bool _isIp(String value) => InternetAddress.tryParse(value) != null;

  /// IPv6 in brackets, as a URL host.
  static String _bracketed(String host) {
    final parsed = InternetAddress.tryParse(host);
    return parsed?.type == InternetAddressType.IPv6
        ? '[${parsed!.address}]'
        : parsed?.address ?? host;
  }
}

const publicResolvers = <Resolver>[
  Resolver(
    id: 'google',
    name: 'Google',
    desc: 'Normal',
    host: 'dns.google',
    ips: Ips(
      v4: ['8.8.8.8', '8.8.4.4'],
      v6: ['2001:4860:4860::8888', '2001:4860:4860::8844'],
    ),
    bootstraps: Ips(
      v4: ['8.8.8.8', '8.8.4.4'],
      v6: ['2001:4860:4860::8888', '2001:4860:4860::8844'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    doq: true,
    fakeSni: true,
  ),
  Resolver(
    id: 'cloudflare',
    name: 'Cloudflare',
    desc: 'Normal',
    host: 'one.one.one.one',
    ips: Ips(
      v4: ['1.1.1.1', '1.0.0.1'],
      v6: ['2606:4700:4700::1111', '2606:4700:4700::1001'],
    ),
    bootstraps: Ips(
      v4: ['1.1.1.1', '1.0.0.1'],
      v6: ['2606:4700:4700::1111', '2606:4700:4700::1001'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    fakeSni: true,
  ),
  Resolver(
    name: 'Cloudflare Security',
    desc: 'Malware',
    host: 'security.cloudflare-dns.com',
    ips: Ips(
      v4: ['1.1.1.2', '1.0.0.2'],
      v6: ['2606:4700:4700::1112', '2606:4700:4700::1002'],
    ),
    bootstraps: Ips(
      v4: ['1.1.1.2', '1.0.0.2'],
      v6: ['2606:4700:4700::1112', '2606:4700:4700::1002'],
    ),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'Cloudflare Family',
    desc: 'Malware, Adult content',
    host: 'family.cloudflare-dns.com',
    ips: Ips(
      v4: ['1.1.1.3', '1.0.0.3'],
      v6: ['2606:4700:4700::1113', '2606:4700:4700::1003'],
    ),
    bootstraps: Ips(
      v4: ['1.1.1.3', '1.0.0.3'],
      v6: ['2606:4700:4700::1113', '2606:4700:4700::1003'],
    ),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'Quad9',
    desc: 'Malware, DNSSEC',
    host: 'dns.quad9.net',
    ips: Ips(
      v4: ['9.9.9.9', '149.112.112.112'],
      v6: ['2620:fe::fe', '2620:fe::9'],
    ),
    bootstraps: Ips(
      v4: ['9.9.9.9', '149.112.112.112'],
      v6: ['2620:fe::fe', '2620:fe::9'],
    ),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    id: 'quad9',
    name: 'Quad9 Unsecured',
    desc: 'No Malware blocking',
    host: 'dns10.quad9.net',
    ips: Ips(
      v4: ['9.9.9.10', '149.112.112.10'],
      v6: ['2620:fe::10', '2620:fe::fe:10'],
    ),
    bootstraps: Ips(
      v4: ['9.9.9.10', '149.112.112.10'],
      v6: ['2620:fe::10', '2620:fe::fe:10'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    fakeSni: true,
  ),
  Resolver(
    name: 'Quad9 Secured',
    desc: 'Malware, DNSSEC, ECS',
    host: 'dns11.quad9.net',
    ips: Ips(
      v4: ['9.9.9.11', '149.112.112.11'],
      v6: ['2620:fe::11', '2620:fe::fe:11'],
    ),
    bootstraps: Ips(
      v4: ['9.9.9.11', '149.112.112.11'],
      v6: ['2620:fe::11', '2620:fe::fe:11'],
    ),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'AdGuard',
    desc: 'Normal',
    host: 'unfiltered.adguard-dns.com',
    ips: Ips(
      v4: ['94.140.14.141', '94.140.14.140'],
      v6: ['2a10:50c0::1:ff', '2a10:50c0::2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.14.141', '94.140.14.140'],
      v6: ['2a10:50c0::1:ff', '2a10:50c0::2:ff'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    doq: true,
  ),
  Resolver(
    name: 'AdGuard Ads',
    desc: 'Ads, Trackers',
    host: 'dns.adguard-dns.com',
    ips: Ips(
      v4: ['94.140.14.14', '94.140.15.15'],
      v6: ['2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.14.14', '94.140.15.15'],
      v6: ['2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    doq: true,
  ),
  Resolver(
    name: 'AdGuard Family',
    desc: 'Ads, Trackers, Adult',
    host: 'family.adguard-dns.com',
    ips: Ips(
      v4: ['94.140.15.16', '94.140.14.15'],
      v6: ['2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.15.16', '94.140.14.15'],
      v6: ['2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff'],
    ),
    tcp: true,
    udp: true,
    doh: true,
    doq: true,
  ),
  Resolver(
    name: 'CleanBrowsing Security',
    desc: 'Malware, Phishing, Cryptomining',
    host: 'doh.cleanbrowsing.org',
    path: '/doh/security-filter',
    ips: Ips(
      v4: ['185.228.168.9', '185.228.169.9'],
      v6: ['2a0d:2a00:1::2', '2a0d:2a00:2::2'],
    ),
    bootstraps: Ips(v4: ['185.228.168.10', '185.228.168.168']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'CleanBrowsing Adult',
    desc: 'Adult content',
    host: 'doh.cleanbrowsing.org',
    path: '/doh/adult-filter',
    ips: Ips(
      v4: ['185.228.168.10', '185.228.169.11'],
      v6: ['2a0d:2a00:1::1', '2a0d:2a00:2::1'],
    ),
    bootstraps: Ips(v4: ['185.228.168.10', '185.228.168.168']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'OpenDNS',
    desc: 'Normal',
    host: 'doh.opendns.com',
    ips: Ips(
      v4: ['208.67.222.222', '208.67.222.220'],
      v6: ['2620:119:35::35', '2620:119:53::53'],
    ),
    bootstraps: Ips(v4: ['146.112.41.2'], v6: ['2620:119:fc::2']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'OpenDNS Family',
    desc: 'Adult content',
    host: 'doh.familyshield.opendns.com',
    ips: Ips(
      v4: ['208.67.222.123', '208.67.220.123'],
      v6: ['2620:119:35::123', '2620:119:53::123'],
    ),
    bootstraps: Ips(v4: ['146.112.41.3'], v6: ['2620:119:fc::3']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'ControlD',
    desc: 'Normal',
    host: 'freedns.controld.com',
    path: '/p0',
    ips: Ips(
      v4: ['76.76.2.0', '76.76.10.0'],
      v6: ['2606:1a40::', '2606:1a40:1::'],
    ),
    bootstraps: Ips(v4: ['76.76.2.11'], v6: ['2606:1a40::11']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'ControlD Ads',
    desc: 'Ads, Tracking',
    host: 'freedns.controld.com',
    path: '/p2',
    ips: Ips(
      v4: ['76.76.2.2', '76.76.10.2'],
      v6: ['2606:1a40::2', '2606:1a40:1::2'],
    ),
    bootstraps: Ips(v4: ['76.76.2.11'], v6: ['2606:1a40::11']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'ControlD Security',
    desc: 'Malware',
    host: 'freedns.controld.com',
    path: '/p1',
    ips: Ips(
      v4: ['76.76.2.1', '76.76.10.1'],
      v6: ['2606:1a40::1', '2606:1a40:1::1'],
    ),
    bootstraps: Ips(v4: ['76.76.2.11'], v6: ['2606:1a40::11']),
    tcp: true,
    udp: true,
    doh: true,
  ),
  Resolver(
    name: 'Google Alias',
    desc: 'Alias of dns.google',
    host: 'dns.google.com',
    ips: Ips(
      v4: ['8.8.8.8', '8.8.4.4'],
      v6: ['2001:4860:4860::8888', '2001:4860:4860::8844'],
    ),
    bootstraps: Ips(
      v4: ['8.8.8.8', '8.8.4.4'],
      v6: ['2001:4860:4860::8888', '2001:4860:4860::8844'],
    ),
  ),
  Resolver(
    name: 'Cloudflare Domain',
    desc: 'Normal',
    host: 'cloudflare-dns.com',
    ips: Ips(
      v4: ['104.16.248.249', '104.16.249.249'],
      v6: ['2606:4700::6810:f8f9', '2606:4700::6810:f9f9'],
    ),
    bootstraps: Ips(
      v4: ['104.16.248.249', '104.16.249.249'],
      v6: ['2606:4700::6810:f8f9', '2606:4700::6810:f9f9'],
    ),
  ),
  Resolver(
    name: 'Cloudflare Alias',
    desc: 'Alias of one.one.one.one',
    host: '1dot1dot1dot1.cloudflare-dns.com',
    ips: Ips(
      v4: ['1.1.1.1', '1.0.0.1'],
      v6: ['2606:4700:4700::1111', '2606:4700:4700::1001'],
    ),
    bootstraps: Ips(
      v4: ['1.1.1.1', '1.0.0.1'],
      v6: ['2606:4700:4700::1111', '2606:4700:4700::1001'],
    ),
  ),
  Resolver(
    name: 'Cloudflare Mozilla',
    desc: 'Normal',
    host: 'mozilla.cloudflare-dns.com',
    ips: Ips(
      v4: ['162.159.61.4', '172.64.41.4'],
      v6: ['2803:f800:53::4', '2a06:98c1:52::4'],
    ),
    bootstraps: Ips(
      v4: ['162.159.61.4', '172.64.41.4'],
      v6: ['2803:f800:53::4', '2a06:98c1:52::4'],
    ),
  ),
  Resolver(
    name: 'Quad9 DNS9',
    desc: 'Malware',
    host: 'dns9.quad9.net',
    ips: Ips(
      v4: ['9.9.9.9', '149.112.112.9'],
      v6: ['2620:fe::fe:9', '2620:fe::9'],
    ),
    bootstraps: Ips(
      v4: ['9.9.9.9', '149.112.112.9'],
      v6: ['2620:fe::fe:9', '2620:fe::9'],
    ),
  ),
  Resolver(
    name: 'Quad9 DNS12',
    desc: 'No Malware blocking, ECS',
    host: 'dns12.quad9.net',
    ips: Ips(
      v4: ['9.9.9.12', '149.112.112.12'],
      v6: ['2620:fe::12', '2620:fe::fe:12'],
    ),
    bootstraps: Ips(
      v4: ['9.9.9.12', '149.112.112.12'],
      v6: ['2620:fe::12', '2620:fe::fe:12'],
    ),
  ),
  Resolver(
    name: 'AdGuard Ads Legacy',
    desc: 'Ads, Trackers',
    host: 'dns.adguard.com',
    ips: Ips(
      v4: ['94.140.14.14', '94.140.15.15'],
      v6: ['2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.14.14', '94.140.15.15'],
      v6: ['2a10:50c0::ad1:ff', '2a10:50c0::ad2:ff'],
    ),
  ),
  Resolver(
    name: 'AdGuard Legacy',
    desc: 'Normal',
    host: 'dns-unfiltered.adguard.com',
    ips: Ips(
      v4: ['94.140.14.140', '94.140.14.141'],
      v6: ['2a10:50c0::1:ff', '2a10:50c0::2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.14.140', '94.140.14.141'],
      v6: ['2a10:50c0::1:ff', '2a10:50c0::2:ff'],
    ),
  ),
  Resolver(
    name: 'AdGuard Family Legacy',
    desc: 'Ads, Trackers, Adult',
    host: 'dns-family.adguard.com',
    ips: Ips(
      v4: ['94.140.14.15', '94.140.15.16'],
      v6: ['2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff'],
    ),
    bootstraps: Ips(
      v4: ['94.140.14.15', '94.140.15.16'],
      v6: ['2a10:50c0::bad1:ff', '2a10:50c0::bad2:ff'],
    ),
  ),
  Resolver(
    name: 'OpenDNS Sandbox',
    desc: 'Sandbox',
    host: 'doh.sandbox.opendns.com',
    ips: Ips(v4: ['146.112.41.4'], v6: ['2620:119:fc::4']),
    bootstraps: Ips(v4: ['146.112.41.4'], v6: ['2620:119:fc::4']),
  ),
  Resolver(
    name: 'Mullvad',
    desc: 'Normal',
    host: 'dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.2'], v6: ['2a07:e340::2']),
    bootstraps: Ips(v4: ['194.242.2.2'], v6: ['2a07:e340::2']),
  ),
  Resolver(
    name: 'Mullvad Alias',
    desc: 'Alias of dns.mullvad.net',
    host: 'doh.mullvad.net',
    ips: Ips(v4: ['194.242.2.2'], v6: ['2a07:e340::2']),
    bootstraps: Ips(v4: ['194.242.2.2'], v6: ['2a07:e340::2']),
  ),
  Resolver(
    name: 'Mullvad Ads',
    desc: 'Ads, Trackers',
    host: 'adblock.dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.3'], v6: ['2a07:e340::3']),
    bootstraps: Ips(v4: ['194.242.2.3'], v6: ['2a07:e340::3']),
  ),
  Resolver(
    name: 'Mullvad Base',
    desc: 'Ads, Trackers, Malware',
    host: 'base.dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.4'], v6: ['2a07:e340::4']),
    bootstraps: Ips(v4: ['194.242.2.4'], v6: ['2a07:e340::4']),
  ),
  Resolver(
    name: 'Mullvad Extended',
    desc: 'Base, Social media',
    host: 'extended.dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.5'], v6: ['2a07:e340::5']),
    bootstraps: Ips(v4: ['194.242.2.5'], v6: ['2a07:e340::5']),
  ),
  Resolver(
    name: 'Mullvad Family',
    desc: 'Extended, Adult, Gambling',
    host: 'family.dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.6'], v6: ['2a07:e340::6']),
    bootstraps: Ips(v4: ['194.242.2.6'], v6: ['2a07:e340::6']),
  ),
  Resolver(
    name: 'Mullvad All',
    desc: 'Family, Social media',
    host: 'all.dns.mullvad.net',
    ips: Ips(v4: ['194.242.2.9'], v6: ['2a07:e340::9']),
    bootstraps: Ips(v4: ['194.242.2.9'], v6: ['2a07:e340::9']),
  ),
  Resolver(
    name: 'DNS.SB',
    desc: 'Normal',
    host: 'doh.sb',
    ips: Ips(v4: ['185.222.222.222', '45.11.45.11'], v6: ['2a09::', '2a11::']),
    bootstraps: Ips(
      v4: ['185.222.222.222', '45.11.45.11'],
      v6: ['2a09::', '2a11::'],
    ),
  ),
  Resolver(
    name: 'Yandex',
    desc: 'Normal',
    host: 'common.dot.dns.yandex.net',
    ips: Ips(
      v4: ['77.88.8.8', '77.88.8.1'],
      v6: ['2a02:6b8::feed:ff', '2a02:6b8:0:1::feed:ff'],
    ),
    bootstraps: Ips(
      v4: ['77.88.8.8', '77.88.8.1'],
      v6: ['2a02:6b8::feed:ff', '2a02:6b8:0:1::feed:ff'],
    ),
  ),
  Resolver(
    name: 'Yandex Safe',
    desc: 'Malware',
    host: 'safe.dot.dns.yandex.net',
    ips: Ips(
      v4: ['77.88.8.88', '77.88.8.2'],
      v6: ['2a02:6b8::feed:bad', '2a02:6b8:0:1::feed:bad'],
    ),
    bootstraps: Ips(
      v4: ['77.88.8.88', '77.88.8.2'],
      v6: ['2a02:6b8::feed:bad', '2a02:6b8:0:1::feed:bad'],
    ),
  ),
  Resolver(
    name: 'Yandex Family',
    desc: 'Malware, Adult',
    host: 'family.dot.dns.yandex.net',
    ips: Ips(
      v4: ['77.88.8.7', '77.88.8.3'],
      v6: ['2a02:6b8::feed:a11', '2a02:6b8:0:1::feed:a11'],
    ),
    bootstraps: Ips(
      v4: ['77.88.8.7', '77.88.8.3'],
      v6: ['2a02:6b8::feed:a11', '2a02:6b8:0:1::feed:a11'],
    ),
  ),
  Resolver(
    name: 'Alibaba',
    desc: 'Normal',
    host: 'dns.alidns.com',
    ips: Ips(
      v4: ['223.5.5.5', '223.6.6.6'],
      v6: ['2400:3200::1', '2400:3200:baba::1'],
    ),
    bootstraps: Ips(
      v4: ['223.5.5.5', '223.6.6.6'],
      v6: ['2400:3200::1', '2400:3200:baba::1'],
    ),
  ),
  Resolver(
    name: 'Tencent DNSPod',
    desc: 'Normal',
    host: 'doh.pub',
    ips: Ips(v4: ['1.12.12.12', '120.53.53.53']),
    bootstraps: Ips(v4: ['1.12.12.12', '120.53.53.53']),
  ),
  Resolver(
    name: 'Tencent DNSPod Alias',
    desc: 'Alias of doh.pub',
    host: 'dns.pub',
    ips: Ips(v4: ['1.12.12.12', '120.53.53.53']),
    bootstraps: Ips(v4: ['1.12.12.12', '120.53.53.53']),
  ),
  Resolver(
    name: '360',
    desc: 'Normal',
    host: 'doh.360.cn',
    ips: Ips(v4: ['101.198.192.33', '101.198.193.29']),
    bootstraps: Ips(v4: ['101.198.192.33', '101.198.193.29']),
  ),
  Resolver(
    name: 'Surfshark',
    desc: 'Normal',
    host: 'dns.surfsharkdns.com',
    ips: Ips(v4: ['194.169.169.169'], v6: ['2a09:a707:169::']),
    bootstraps: Ips(v4: ['194.169.169.169'], v6: ['2a09:a707:169::']),
  ),
  Resolver(
    name: 'TWNIC',
    desc: 'Normal',
    host: 'dns.twnic.tw',
    ips: Ips(v4: ['101.101.101.101'], v6: ['2001:de4::101', '2001:de4::102']),
    bootstraps: Ips(
      v4: ['101.101.101.101'],
      v6: ['2001:de4::101', '2001:de4::102'],
    ),
  ),
  Resolver(
    name: 'IIJ',
    desc: 'Normal',
    host: 'public.dns.iij.jp',
    ips: Ips(
      v4: ['103.2.57.5', '103.2.57.6'],
      v6: ['2001:300::5', '2001:300::6'],
    ),
    bootstraps: Ips(
      v4: ['103.2.57.5', '103.2.57.6'],
      v6: ['2001:300::5', '2001:300::6'],
    ),
  ),
  Resolver(
    name: 'Switch',
    desc: 'Normal',
    host: 'dns.switch.ch',
    ips: Ips(
      v4: ['130.59.31.248', '130.59.31.251'],
      v6: ['2001:620:0:ff::2', '2001:620:0:ff::3'],
    ),
    bootstraps: Ips(
      v4: ['130.59.31.248', '130.59.31.251'],
      v6: ['2001:620:0:ff::2', '2001:620:0:ff::3'],
    ),
  ),
  Resolver(
    name: 'Digitale Gesellschaft',
    desc: 'Normal',
    host: 'dns.digitale-gesellschaft.ch',
    ips: Ips(
      v4: ['185.95.218.42', '185.95.218.43'],
      v6: ['2a05:fc84::42', '2a05:fc84::43'],
    ),
    bootstraps: Ips(
      v4: ['185.95.218.42', '185.95.218.43'],
      v6: ['2a05:fc84::42', '2a05:fc84::43'],
    ),
  ),
  Resolver(
    name: 'Njalla',
    desc: 'Normal',
    host: 'dns.njal.la',
    ips: Ips(v4: ['95.215.19.53'], v6: ['2001:67c:2354:2::53']),
    bootstraps: Ips(v4: ['95.215.19.53'], v6: ['2001:67c:2354:2::53']),
  ),
  Resolver(
    name: 'LibreDNS',
    desc: 'Normal',
    host: 'doh.libredns.gr',
    ips: Ips(v4: ['116.202.176.26'], v6: ['2a01:4f8:1c0c:8274::1']),
    bootstraps: Ips(v4: ['116.202.176.26'], v6: ['2a01:4f8:1c0c:8274::1']),
  ),
  Resolver(
    name: 'Applied Privacy',
    desc: 'Normal',
    host: 'doh.applied-privacy.net',
    ips: Ips(v4: ['146.255.56.98'], v6: ['2a02:1b8:10:234::2']),
    bootstraps: Ips(v4: ['146.255.56.98'], v6: ['2a02:1b8:10:234::2']),
  ),
  Resolver(
    name: 'Brahma World',
    desc: 'Normal',
    host: 'dns.brahma.world',
    ips: Ips(v4: ['157.90.124.62'], v6: ['2a01:4f8:1c1c:f5e1::1']),
    bootstraps: Ips(v4: ['157.90.124.62'], v6: ['2a01:4f8:1c1c:f5e1::1']),
  ),
  Resolver(
    name: 'Andrews & Arnold',
    desc: 'Normal',
    host: 'dns.aa.net.uk',
    ips: Ips(
      v4: ['217.169.20.22', '217.169.20.23'],
      v6: ['2001:8b0::2022', '2001:8b0::2023'],
    ),
    bootstraps: Ips(
      v4: ['217.169.20.22', '217.169.20.23'],
      v6: ['2001:8b0::2022', '2001:8b0::2023'],
    ),
  ),
];
