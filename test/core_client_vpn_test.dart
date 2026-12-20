import 'package:bpb/services/core/core.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeCoreTransport implements CoreTransport {
  final List<({String method, Map<String, dynamic>? params})> calls = [];
  Map<String, dynamic> response;

  _FakeCoreTransport([Map<String, dynamic>? response])
    : response = response ?? const {};

  @override
  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
  ]) async {
    calls.add((method: method, params: params));
    return response;
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('CoreClient VPN methods', () {
    test(
      'init sends assetDir only, or assetDir and non-empty logDir',
      () async {
        final transport = _FakeCoreTransport();
        final client = CoreClient(transport);

        await client.init('/assets');
        await client.init('/assets', logDir: '/logs');
        await client.init('/assets', logDir: '');

        expect(transport.calls.map((call) => call.params).toList(), [
          {'assetDir': '/assets'},
          {'assetDir': '/assets', 'logDir': '/logs'},
          {'assetDir': '/assets'},
        ]);
      },
    );

    test('startVpn sends all supplied options and supports tor', () async {
      final transport = _FakeCoreTransport();
      final client = CoreClient(transport);
      final config = {'outbounds': []};
      final ssh = {'host': 'example.org'};
      final psiphon = {'binary': 'psiphon'};
      final tor = {'binary': 'tor'};

      await client.startVpn(
        config: config,
        tunFd: 12,
        verify: true,
        ssh: ssh,
        psiphon: psiphon,
      );
      await client.startVpn(config: config, tor: tor);

      expect(transport.calls[0].method, 'vpn.start');
      expect(transport.calls[0].params, {
        'config': config,
        'tunFd': 12,
        'verify': true,
        'ssh': ssh,
        'psiphon': psiphon,
      });
      expect(transport.calls[1].params, {
        'config': config,
        'tunFd': 0,
        'verify': false,
        'tor': tor,
      });
    });

    test('startVpn minimal sends defaults and omits optional exits', () async {
      final transport = _FakeCoreTransport();
      final client = CoreClient(transport);

      await client.startVpn(config: {'inbounds': []});

      expect(transport.calls.single.params, {
        'config': {'inbounds': []},
        'tunFd': 0,
        'verify': false,
      });
    });

    test(
      'stopVpn and vpnState use their methods and preserve the response',
      () async {
        final state = {
          'state': 'connected',
          'detail': 'Ready',
          'connectedAt': '2026-12-14T10:00:00Z',
        };
        final transport = _FakeCoreTransport(state);
        final client = CoreClient(transport);

        await client.stopVpn();
        expect(await client.vpnState(), same(state));
        expect(transport.calls.map((call) => call.method), [
          'vpn.stop',
          'vpn.state',
        ]);
        expect(transport.calls.first.params, isNull);
      },
    );

    test(
      'pollVpn defaults timeout and omits max, preserving event order as maps',
      () async {
        final events = [
          {'state': 'connecting'},
          {'state': 'connected', 'connectedAt': 'now'},
        ];
        final transport = _FakeCoreTransport({'events': events});
        final client = CoreClient(transport);

        final result = await client.pollVpn();

        expect(transport.calls.single.method, 'vpn.poll');
        expect(transport.calls.single.params, {'timeoutMs': 1000});
        expect(result, events);
      },
    );

    test('pollVpn sends max and clamps timeoutMs to 5000', () async {
      final transport = _FakeCoreTransport({'events': []});
      final client = CoreClient(transport);

      await client.pollVpn(timeoutMs: 9000, max: 25);

      expect(transport.calls.single.params, {'timeoutMs': 5000, 'max': 25});
    });

    test('pollVpn clamps negative timeoutMs to zero', () async {
      final transport = _FakeCoreTransport({'events': []});
      final client = CoreClient(transport);

      await client.pollVpn(timeoutMs: -10);

      expect(transport.calls.single.params, {'timeoutMs': 0});
    });

    test('pollVpn accepts generic maps and returns an empty list when events is missing', () async {
      final transport = _FakeCoreTransport({
        'events': [
          <Object?, Object?>{'state': 'connecting'},
          <Object?, Object?>{'state': 'connected'},
        ],
      });
      final client = CoreClient(transport);

      final events = await client.pollVpn();
      expect(events, [
        {'state': 'connecting'},
        {'state': 'connected'},
      ]);

      transport.response = {};
      expect(await client.pollVpn(), isEmpty);
    });

    test(
      'pollVpn rejects a non-list events value with CoreException',
      () async {
        final transport = _FakeCoreTransport({'events': 'invalid'});
        final client = CoreClient(transport);

        await expectLater(
          client.pollVpn(),
          throwsA(
            isA<CoreException>()
                .having(
                  (error) => error.message,
                  'message',
                  'Invalid VPN events.',
                )
                .having((error) => error.method, 'method', 'vpn.poll'),
          ),
        );
      },
    );

    test('pollVpn rejects non-map list entries with CoreException', () async {
      final transport = _FakeCoreTransport({
        'events': ['invalid'],
      });
      final client = CoreClient(transport);

      await expectLater(client.pollVpn(), throwsA(isA<CoreException>()));
    });
  });
}
