import 'dart:math';

final _domainRegex = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
  caseSensitive: false,
);

bool isDomain(String value) => _domainRegex.hasMatch(value);

int endpointPort(String endpoint) => Uri.http(endpoint).port;

String endpointHost(String endpoint) => Uri.http(endpoint).host;

/// A DNS setting as Xray's DNS takes it: DoQ only exists as quic+local (sent directly).
String xrayDns(String dns) =>
    dns.startsWith('quic://') ? 'quic+local://${dns.substring(7)}' : dns;

/// A random URL path of 16-32 letters and digits.
// String randomPath(Random random) {
//   const chars =
//       'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
//   final length = 16 + random.nextInt(17);
//   return '/${List.generate(length, (_) => chars[random.nextInt(chars.length)]).join()}';
// }

/// [input] with each letter randomly upper-cased (0x20 case randomization).
String randomizeCase(Random random, String input) =>
    input.split('').map((c) => random.nextBool() ? c.toUpperCase() : c).join();
