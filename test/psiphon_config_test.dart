import 'package:bpb/services/psiphon/psiphon_config.dart';
import 'package:bpb/services/xray/builds/constants.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final Map<String, dynamic> base = {
    'SponsorId': 'sponsor',
    'EgressRegion': 'ignored',
    'ClientPlatform': 'old',
  };

  test('adds the app fields to the bundled config, and they win', () {
    final config = buildPsiphonConfig(
      base: base,
      dataDir: '/data/psiphon',
      region: 'DE',
      direct: false,
      clientPlatform: 'Android_BPB',
      extra: {
        'LimitTunnelProtocols': ['FRONTED-MEEK-OSSH'],
        'EgressRegion': 'US',
      },
    );
    expect(config['SponsorId'], 'sponsor');
    expect(config['LimitTunnelProtocols'], ['FRONTED-MEEK-OSSH']);
    expect(config['DataRootDirectory'], '/data/psiphon');
    expect(config['EgressRegion'], 'DE');
    expect(config['ClientPlatform'], 'Android_BPB');
    expect(config['BpbSocksListen'], '127.0.0.1:$exitPort');
    expect(config['BpbDnsListen'], '127.0.0.1:$exitDnsPort');
    expect(config['UpstreamProxyURL'], 'socks5://127.0.0.1:$exitUpstreamPort');
  });

  test('the fastest region is an empty one', () {
    final config = buildPsiphonConfig(
      base: base,
      dataDir: '/data/psiphon',
      region: '',
      direct: false,
      clientPlatform: 'Windows_BPB',
    );
    expect(config['EgressRegion'], '');
    expect(config['ClientPlatform'], 'Windows_BPB');
  });

  test('a direct connection has no upstream proxy', () {
    final config = buildPsiphonConfig(
      base: {...base, 'UpstreamProxyURL': 'socks5://127.0.0.1:1'},
      dataDir: '/data/psiphon',
      region: '',
      direct: true,
      clientPlatform: 'Windows_BPB',
      extra: {'UpstreamProxyURL': 'socks5://127.0.0.1:2'},
    );
    expect(config.containsKey('UpstreamProxyURL'), isFalse);
  });

  test('does not change what it is given', () {
    final extra = <String, dynamic>{
      'LimitTunnelProtocols': ['OSSH'],
    };
    buildPsiphonConfig(
      base: base,
      dataDir: '/data/psiphon',
      region: 'DE',
      direct: false,
      clientPlatform: 'Android_BPB',
      extra: extra,
    );
    expect(base['EgressRegion'], 'ignored');
    expect(extra.keys, ['LimitTunnelProtocols']);
  });
}
