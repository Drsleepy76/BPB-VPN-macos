import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/core/core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MockTransport implements CoreTransport {
  final List<({String method, Map<String, dynamic>? params})> calls = [];
  final Future<Map<String, dynamic>> Function(
    String method,
    Map<String, dynamic>? params,
  )
  _handler;
  bool closed = false;

  _MockTransport(this._handler);

  @override
  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
  ]) {
    calls.add((method: method, params: params));
    return _handler(method, params);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _FakeCoreProcess extends Fake implements Process {
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();
  final List<Map<String, dynamic>> requests = [];
  late final IOSink _stdin = IOSink(_input.sink);

  _FakeCoreProcess({
    void Function(Map<String, dynamic> req, _FakeCoreProcess proc)? onRequest,
  }) {
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final decoded = jsonDecode(line) as Map<String, dynamic>;
          requests.add(decoded);
          onRequest?.call(decoded, this);
        }, onDone: () => finish(0));
  }

  void emitStdout(String line) => _output.add(utf8.encode('$line\n'));
  void emitStderr(String text) => _error.add(utf8.encode(text));

  void finish(int code) {
    if (_exit.isCompleted) return;
    _exit.complete(code);
    _output.close();
    _error.close();
  }

  @override
  IOSink get stdin => _stdin;

  @override
  Stream<List<int>> get stdout => _output.stream;

  @override
  Stream<List<int>> get stderr => _error.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    finish(1);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreClient', () {
    test('maps typed methods to core/api names and payloads', () async {
      var pollCount = 0;
      final transport = _MockTransport((method, params) async {
        return switch (method) {
          'core.init' => const {},
          'core.version' => {'xray': '1.25.0'},
          'xray.start' => {'running': true},
          'xray.stop' => {'running': false},
          'xray.state' => {'running': true},
          'xray.delay' => {'delay': 123},
          'xray.myip' => {
            'ip': '1.2.3.4',
            'country_code': 'US',
            'organization_name': 'Example ISP',
          },
          'xray.traffic' => {
            'proxyUp': 1024,
            'proxyDown': 4096,
            'directUp': 7,
            'directDown': 9,
          },
          'xray.browserDialer' => const {},
          'ssh.start' => {'running': true},
          'ssh.stop' => {'running': false},
          'ssh.state' => {'running': false},
          'ssh.hostKey' => {'hostKey': 'SHA256:abc'},
          'geo.cidrs' => {'cidrs': '1.1.1.0/24\n1.0.0.0/24'},
          'dns.check' => {'ok': true, 'latencyMs': 42},
          'ech.gateway' => const {},
          'scanner.start' => const {},
          'scanner.pause' => const {},
          'scanner.resume' => const {},
          'scanner.stop' => const {},
          'scanner.state' => {'running': false},
          'events.poll' => () {
            pollCount++;
            if (pollCount == 1) return {'event': null};
            if (pollCount == 2) {
              return {
                'event': {'type': 'progress', 'completed': 1, 'total': 2},
              };
            }
            return {
              'event': {'type': 'done'},
            };
          }(),
          _ => throw StateError('Unexpected method: $method'),
        };
      });

      final client = CoreClient(transport);

      await client.init('/tmp/assets');
      expect(await client.version(), '1.25.0');
      expect(
        await client.startXray({'log': {}}, tunFd: 9, verify: true),
        isTrue,
      );
      expect(await client.xrayState(), isTrue);
      expect(await client.measureDelay(url: 'https://example.com'), 123);
      final ip = await client.myIp('https://ip.example.com');
      expect(ip.ip, '1.2.3.4');
      expect(ip.countryCode, 'US');
      expect(ip.organizationName, 'Example ISP');
      final traffic = await client.traffic();
      expect(traffic.proxyUp, 1024);
      expect(traffic.proxyDown, 4096);
      expect(traffic.directUp, 7);
      expect(traffic.directDown, 9);
      await client.setBrowserDialer('127.0.0.1:8080');
      expect(await client.stopXray(), isFalse);

      expect(
        await client.startSsh({
          'host': 'example.com',
          'port': 22,
          'user': 'root',
        }),
        isTrue,
      );
      expect(await client.sshHostKey(), 'SHA256:abc');
      expect(await client.sshState(), isFalse);
      expect(await client.stopSsh(), isFalse);

      expect(await client.geoCidrs('cloudflare'), '1.1.1.0/24\n1.0.0.0/24');
      expect(await client.checkDns({'server': '1.1.1.1'}), {
        'ok': true,
        'latencyMs': 42,
      });
      await client.startEchGateway();

      await client.startScanner({'protocol': 'vless'});
      await client.pauseScanner();
      await client.resumeScanner();
      await client.stopScanner();
      expect(await client.scannerState(), isFalse);

      expect(await client.pollEvent(timeoutMs: 500), isNull);
      expect(await client.pollEvent(timeoutMs: 500), {
        'type': 'progress',
        'completed': 1,
        'total': 2,
      });
      expect(await client.pollEvent(timeoutMs: 9000), {'type': 'done'});
      expect(
        transport.calls.where((c) => c.method == 'events.poll').last.params,
        {'timeoutMs': 5000},
      );

      await client.close();
      expect(transport.closed, isTrue);

      final startCall = transport.calls.firstWhere(
        (c) => c.method == 'xray.start',
      );
      expect(startCall.params, {
        'config': {'log': {}},
        'tunFd': 9,
        'verify': true,
      });
    });

    test('propagates CoreException on invalid response shape', () async {
      final transport = _MockTransport((_, _) async => {'delay': 'bad'});
      final client = CoreClient(transport);
      await expectLater(client.measureDelay(), throwsA(isA<CoreException>()));
    });
  });

  group('ProcessCoreTransport', () {
    test('supports concurrent out-of-order requests matched by id', () async {
      late _FakeCoreProcess proc;
      var launchCount = 0;

      final transport = ProcessCoreTransport(
        executablePath: 'bpb-core',
        startProcess: (exe, args, {workingDirectory}) async {
          launchCount++;
          proc = _FakeCoreProcess(
            onRequest: (req, p) {
              // Wait until both requests have arrived, then reply in reverse order.
              if (p.requests.length == 2) {
                final first = p.requests[0];
                final second = p.requests[1];
                p.emitStdout(
                  jsonEncode({
                    'id': second['id'],
                    'success': true,
                    'data': {'which': 'second'},
                  }),
                );
                p.emitStdout(
                  jsonEncode({
                    'id': first['id'],
                    'success': true,
                    'data': {'which': 'first'},
                  }),
                );
              }
            },
          );
          return proc;
        },
      );

      await transport.ensureStarted();
      final f1 = transport.send('core.version');
      final f2 = transport.send('xray.state');
      final results = await Future.wait([f1, f2]);

      expect(launchCount, 1);
      expect(results[0], {'which': 'first'});
      expect(results[1], {'which': 'second'});

      await transport.close();
      expect(transport.isRunning, isFalse);
    });

    test(
      'forwards stderr and throws CoreException on error response',
      () async {
        final stderrChunks = <String>[];
        late _FakeCoreProcess proc;

        final transport = ProcessCoreTransport(
          executablePath: 'bpb-core',
          onStderr: stderrChunks.add,
          startProcess: (exe, args, {workingDirectory}) async {
            proc = _FakeCoreProcess(
              onRequest: (req, p) {
                p.emitStderr('log line\n');
                p.emitStdout(
                  jsonEncode({
                    'id': req['id'],
                    'success': false,
                    'error': 'boom',
                  }),
                );
              },
            );
            return proc;
          },
        );

        await transport.ensureStarted();
        await expectLater(
          transport.send('xray.stop'),
          throwsA(
            isA<CoreException>()
                .having((e) => e.message, 'message', 'boom')
                .having((e) => e.method, 'method', 'xray.stop'),
          ),
        );
        expect(stderrChunks.join(), contains('log line'));
        await transport.close();
      },
    );

    test('fails pending requests and invokes onExit on crash', () async {
      late _FakeCoreProcess proc;
      int? exitCodeSeen;
      var launchCount = 0;

      final transport = ProcessCoreTransport(
        executablePath: 'bpb-core',
        onExit: (code) => exitCodeSeen = code,
        startProcess: (exe, args, {workingDirectory}) async {
          launchCount++;
          proc = _FakeCoreProcess(onRequest: (_, p) => p.finish(2));
          return proc;
        },
      );

      await transport.ensureStarted();
      await expectLater(
        transport.send('core.version'),
        throwsA(isA<CoreException>()),
      );
      expect(exitCodeSeen, 2);
      expect(transport.isRunning, isFalse);

      // A crashed core is not restarted behind the owner's back: a new process
      // would not be initialized.
      await expectLater(
        transport.send('xray.state'),
        throwsA(
          isA<CoreException>().having(
            (e) => e.message,
            'message',
            contains('not running'),
          ),
        ),
      );
      expect(launchCount, 1);
    });

    test('does not send or start after close', () async {
      var launchCount = 0;
      final transport = ProcessCoreTransport(
        executablePath: 'bpb-core',
        startProcess: (exe, args, {workingDirectory}) async {
          launchCount++;
          return _FakeCoreProcess();
        },
      );

      await transport.ensureStarted();
      await transport.close();

      await expectLater(
        transport.send('core.version'),
        throwsA(isA<CoreException>()),
      );
      await expectLater(
        transport.ensureStarted(),
        throwsA(isA<CoreException>()),
      );
      expect(launchCount, 1);
    });

    test('does not send before the process is started', () async {
      final transport = ProcessCoreTransport(
        executablePath: 'bpb-core',
        startProcess: (exe, args, {workingDirectory}) async =>
            throw StateError('must not start'),
      );
      await expectLater(
        transport.send('core.version'),
        throwsA(isA<CoreException>()),
      );
    });
  });

  group('ChannelCoreTransport', () {
    const channel = MethodChannel('bpb/core_test');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test(
      'sends JSON request and decodes response over MethodChannel',
      () async {
        String? capturedMethod;
        Map<String, dynamic>? capturedPayload;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              capturedMethod = call.method;
              capturedPayload =
                  jsonDecode(call.arguments as String) as Map<String, dynamic>;
              return jsonEncode({
                'id': capturedPayload!['id'],
                'success': true,
                'data': {'xray': '1.25.0'},
              });
            });

        final transport = ChannelCoreTransport(channel: channel);
        final data = await transport.send('core.version');

        expect(capturedMethod, 'core.invoke');
        expect(capturedPayload?['method'], 'core.version');
        expect(data, {'xray': '1.25.0'});
      },
    );

    test('throws CoreException on error response or after close', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final req =
                jsonDecode(call.arguments as String) as Map<String, dynamic>;
            return jsonEncode({
              'id': req['id'],
              'success': false,
              'error': 'not initialized',
            });
          });

      final transport = ChannelCoreTransport(channel: channel);
      await expectLater(
        transport.send('xray.state'),
        throwsA(
          isA<CoreException>().having(
            (e) => e.message,
            'message',
            'not initialized',
          ),
        ),
      );

      await transport.close();
      await expectLater(
        transport.send('core.version'),
        throwsA(isA<CoreException>()),
      );
    });
  });
}
