import 'package:bpb/services/tor/tor_config.dart';
import 'package:bpb/services/xray/builds/constants.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('writes the exit torrc with the shared control port', () {
    final torrc = const TorConfig(
      dataDirectory: '/data/tor',
      socksPort: 10829,
      dnsPort: 10830,
      controlPort: torControlPort,
      region: 'DE',
      upstreamSocksPort: 10828,
      bridges: ['obfs4 1.2.3.4:443 FP cert=x iat-mode=0'],
      lyrebird: '/lib/liblyrebird.so',
    ).toTorrc();
    expect(torrc, contains('SocksPort 127.0.0.1:10829'));
    expect(torrc, contains('ControlPort 127.0.0.1:10831'));
    expect(torrc, contains('ExitNodes {de}'));
    expect(torrc, contains('Socks5Proxy 127.0.0.1:10828'));
    expect(
      torrc,
      contains('ClientTransportPlugin snowflake exec /lib/liblyrebird.so'),
    );
    expect(torrc, contains('Bridge obfs4 1.2.3.4:443 FP cert=x iat-mode=0'));
    expect(torrc, isNot(contains('__OwningControllerProcess')));
  });

  test('the wizard torrc has an HTTP proxy and no SOCKS port', () {
    final torrc = const TorConfig(
      dataDirectory: '/data/tor',
      httpTunnelPort: torHttpPort,
      controlPort: torControlPort,
    ).toTorrc();
    expect(torrc, contains('SocksPort 0'));
    expect(torrc, contains('HTTPTunnelPort 127.0.0.1:10832'));
    expect(torrc, isNot(contains('__OwningControllerProcess')));
  });

  test(
    'rewrites snowflake bridges for AMP and rejects bad custom ones',
    () async {
      final bridges = await resolveTorBridges(
        type: 'snowflake-amp',
        custom: const [],
        readPtConfig: () async => '{"bridges":{"snowflake":["snowflake 192.0.2.3:80 FP url=https://old/ front=x"]}}',
      );
      expect(bridges.single, contains('ampcache=https://cdn.ampproject.org/'));
      expect(bridges.single, isNot(contains('url=https://old/')));
      expect(
        () => resolveTorBridges(
          type: 'custom',
          custom: const ['a\nb'],
          readPtConfig: () async => '',
        ),
        throwsA(isA<StateError>()),
      );
    },
  );
}
