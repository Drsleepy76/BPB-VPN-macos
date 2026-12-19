import '../resolver.dart';

/// Cloudflare TLS ports. Plain-HTTP ports aren't offered: Xray refuses VLESS without TLS.
const httpsPorts = [443, 8443, 2053, 2083, 2087, 2096];
const probeUrl = 'https://www.gstatic.com/generate_204';

/// Direct internet check for the burst observatory (Cloudflare's captive-portal check).
const connectivityUrl = 'http://cp.cloudflare.com/generate_204';

/// Fake SNI DoH servers
typedef FakeSniServer = ({String address, List<String> bootstraps, String sni});
final fakeSniServers = <String, FakeSniServer>{
  for (final s in publicResolvers.where((s) => s.fakeSni))
    s.id!: (
      address: s.ips.v4.first,
      bootstraps: s.bootstraps.all(),
      sni: s.host,
    ),
};

/// Recent pings averaged per outbound by the burst observatory.
const probeSamples = 3;
const localProxyPort = 10808;

/// Psiphon / Tor exit (run by the core: core/psiphon, core/tor): it dials its servers through the psiphon-in /
/// tor-in inbound, and serves SOCKS5 for the exit outbound (Psiphon: TCP and UDP; Tor: TCP).
const exitUpstreamPort = 10828;
const exitPort = 10829;

/// SSH's local SOCKS connection outbound, separate from the exit-process SOCKS port.
const sshPort = 1080;

/// The exit process's DNS server, the remote DNS of the Psiphon / Tor types: Tor's DNSPort,
/// or Psiphon's own resolver (psiphon/dns.go).
const exitDnsPort = 10830;

const int torControlPort = 10831;
