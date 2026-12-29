import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/vpn_channel.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'local_proxy.dart';

/// The two exit IPs the BPB panel shows: one for sites behind Cloudflare
/// (reached through the worker's proxy IP) and one for all other sites.
/// When disconnected, [local] holds the phone's real ISP IP/ISP.
class MyIps {
  final ({String ip, String? isp, String? countryCode})? cloudflare;
  final ({String ip, String? isp, String? countryCode})? other;
  final ({String ip, String? isp, String? countryCode})? local;
  const MyIps({this.cloudflare, this.other, this.local});

  /// True when connected (has tunnel exit IPs).
  bool get isConnected => cloudflare != null || other != null;

  /// True when disconnected but we have a local ISP IP.
  bool get hasLocal => local != null;
}

/// Fetches exit IPs through the tunnel when connected, and always fetches the local ISP IP.
Future<MyIps> fetchMyIps({required bool connected}) async {
  final local = await fetchMyIspIp();

  if (!connected) {
    return MyIps(local: local);
  }

  final nocache = DateTime.now().millisecondsSinceEpoch.toString();
  final uri = Uri.https('ipv4.geojs.io', '/v1/ip/geo.json', {
    'nocache': nocache,
  }).toString();
  final uriCf = Uri.https('ifconfig.io', '/all.json', {
    'nocache': nocache,
  }).toString();
  try {
    final results = await Future.wait([
      VpnChannel.getMyIp(uriCf),
      VpnChannel.getMyIp(uri),
    ]);
    return MyIps(cloudflare: results[0], other: results[1], local: local);
  } catch (_) {
    return MyIps(local: local);
  }
}

/// Local ISP IP
Future<({String ip, String? isp, String? countryCode})?> fetchMyIspIp() async {
  try {
    final uri = Uri.https('ipv4.geojs.io', '/v1/ip/geo.json', {
      'nocache': DateTime.now().millisecondsSinceEpoch.toString(),
    });

    final response = await http.get(uri).timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) return null;
    final data = jsonDecode(response.body);

    return (
      ip: data['ip'] as String,
      isp: data['organization_name'] as String?,
      countryCode: data['country_code'] as String?,
    );
  } catch (_) {
    return null;
  }
}

/// HTTP client that goes through the tunnel when [proxyPort] is set.
http.Client proxiedClient(
  int? proxyPort, {
  Duration connectTimeout = const Duration(seconds: 15),
}) {
  final inner = HttpClient()..connectionTimeout = connectTimeout;
  if (proxyPort != null) LocalProxy.apply(inner, port: proxyPort);
  return IOClient(inner);
}

/// Lower rank = preferred. Null = not a LAN interface (cellular, VPN, virtual...).
int? _rank(String rawName) {
  final n = rawName.toLowerCase();

  if (Platform.isAndroid) {
    if (n.startsWith('wlan')) return 0; // Wi-Fi
    if (n.startsWith('swlan') || n.startsWith('ap')) return 1; // hotspot
    if (n.startsWith('rndis') || n.startsWith('usb') || n.startsWith('eth')) {
      return 2; // tethering
    }
    return null;
  }

  if (Platform.isLinux) {
    if (n.startsWith('wl')) return 0; // wlan0, wlp3s0
    if (n.startsWith('ap')) return 1; // hotspot
    if (n.startsWith('eth') || n.startsWith('en') || n.startsWith('usb')) {
      return 2; // eth0, enp*, eno*, enx*
    }
    return null; // docker, veth, br-, virbr, tun, tailscale, ...
  }

  if (Platform.isMacOS) {
    // en0 is Wi-Fi on most Macs, en1+ Ethernet/Thunderbolt adapters.
    if (n == 'en0') return 0;
    if (RegExp(r'^en\d+$').hasMatch(n)) return 2;
    return null; // utun, bridge, awdl, llw, ...
  }

  if (Platform.isWindows) {
    // Names are localized friendly names, so use a denylist instead of an allowlist.
    const virtual = [
      'vethernet',
      'virtualbox',
      'vmware',
      'vmnet',
      'hyper-v',
      'wsl',
      'docker',
      'loopback',
      'bluetooth',
      'tailscale',
      'wireguard',
      'vpn',
      'tap',
      'tun',
      'npcap',
    ];
    if (virtual.any(n.contains)) return null;
    if (n.contains('wi-fi') || n.contains('wlan') || n.contains('wireless')) {
      return 0;
    }
    if (n.startsWith('local area connection*')) {
      return 1; // Mobile Hotspot adapter
    }
    return 2; // Ethernet and localized equivalents
  }

  return null;
}

/// This device's IPv4 address on a local network, or null if it's on none.
Future<String?> lanIPv4() async {
  try {
    final found = <(int rank, int order, String ip)>[];
    var order = 0;
    for (final i in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    )) {
      final r = _rank(i.name);
      if (r == null) continue;
      for (final a in i.addresses) {
        if (!a.isLoopback && !a.isLinkLocal) found.add((r, order++, a.address));
      }
    }
    found.sort((a, b) {
      final c = a.$1.compareTo(b.$1);
      return c != 0 ? c : a.$2.compareTo(b.$2); // stable tie-break
    });
    return found.firstOrNull?.$3;
  } catch (_) {
    return null;
  }
}
