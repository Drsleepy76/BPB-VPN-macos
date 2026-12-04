import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/windows_core.dart';
import 'package:bpb/services/windows_exit.dart';
import 'package:bpb/services/windows_logs.dart';
import 'package:flutter_test/flutter_test.dart';

class _ExitProcess extends Fake implements Process {
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();
  late final IOSink _stdin = IOSink(_input.sink);

  _ExitProcess() {
    _input.stream.listen((_) {}, onDone: () => finish(0));
  }

  void line(String line) => _output.add(utf8.encode('$line\n'));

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

class _CoreProcess extends Fake implements Process {
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();
  final commands = <Map<String, dynamic>>[];
  final bool failStart;
  final bool controlledScanner;
  bool scannerStopped = false;
  late final IOSink _stdin = IOSink(_input.sink);

  _CoreProcess({this.failStart = false, this.controlledScanner = false}) {
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) async {
            final command = Map<String, dynamic>.from(jsonDecode(line) as Map);
            commands.add(command);
            final method = command['method'];
            if (method == 'scannerStop') scannerStopped = true;
            if (method == 'scannerPoll' && controlledScanner) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            final response = switch (method) {
              'start' when failStart => {
                'state': 'disconnected',
                'error': 'bad config',
              },
              'start' => {'state': 'connected'},
              'stop' => {'state': 'disconnected'},
              'delay' => {'state': 'connected', 'delay': 12},
              'traffic' => {
                'state': 'connected',
                'traffic': {'proxyUp': 10, 'proxyDown': 20},
              },
              'sshHostKey' => {'state': 'connected', 'hostKey': 'SHA256:test'},
              'scannerCidrs' => {
                'state': 'disconnected',
                'cidrs': '192.0.2.0/24\n',
              },
              'scannerStart' ||
              'scannerStop' ||
              'scannerPause' ||
              'scannerResume' => {'state': 'disconnected'},
              'scannerPoll' => {
                'state': 'disconnected',
                if (!controlledScanner || scannerStopped)
                  'event': {
                    'type': scannerStopped ? 'stopped' : 'done',
                    'results': [
                      {'ip': '192.0.2.1', 'httpMillis': 12.0},
                    ],
                  },
              },
              'myip' => {
                'state': 'connected',
                'geo': {'ip': '127.0.0.1', 'country_code': 'US'},
              },
              _ => {'state': 'disconnected', 'error': 'unexpected command'},
            };
            _output.add(utf8.encode('${jsonEncode(response)}\n'));
          },
          onDone: () {
            _output.close();
            _error.close();
            if (!_exit.isCompleted) _exit.complete(0);
          },
        );
  }

  void stderrLine(String line) => _error.add(utf8.encode('$line\n'));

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
    if (!_exit.isCompleted) _exit.complete(1);
    unawaited(_stdin.close());
    return true;
  }
}

void main() {
  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bpb-windows-core-test-');
    for (final name in [
      'bpb.exe',
      'bpb-core.exe',
      'geoip.dat',
      'geosite.dat',
      'wintun.dll',
      'bpb-psiphon.exe',
    ]) {
      await File('${directory.path}${Platform.pathSeparator}$name')
          .writeAsString('');
    }
    await File('${directory.path}${Platform.pathSeparator}psiphon_config.json')
        .writeAsString('{"SponsorId":"test"}');
    final tor = Directory(
      '${directory.path}${Platform.pathSeparator}tor-expert${Platform.pathSeparator}tor',
    );
    await tor.create(recursive: true);
    await File('${tor.path}${Platform.pathSeparator}tor.exe').writeAsString('');
    final transports = Directory(
      '${tor.path}${Platform.pathSeparator}pluggable_transports',
    );
    await transports.create();
    await File('${transports.path}${Platform.pathSeparator}pt_config.json')
        .writeAsString('{"bridges":{"obfs4":["obfs4 192.0.2.1:443"]}}');
    await File('${transports.path}${Platform.pathSeparator}lyrebird.exe')
        .writeAsString('');
  });
  tearDown(() => directory.delete(recursive: true));

  test('starts, communicates and stops the proxy core', () async {
    final process = _CoreProcess();
    late List<String> arguments;
    final core = WindowsCore.forTesting(directory.path, (
      executable,
      args, {
      workingDirectory,
    }) async {
      expect(workingDirectory, directory.path);
      arguments = args;
      return process;
    });
    final events = <Map<String, Object?>>[];
    final subscription = core.events.listen(events.add);
    await core.start(
      {'outbounds': []},
      proxyOnly: true,
      verify: true,
      sshConfig: '{"host":"example"}',
    );
    expect(arguments, isEmpty);
    expect(process.commands.first['verify'], isTrue);
    expect(process.commands.first['ssh'], '{"host":"example"}');
    expect(await core.measureDelay(), 12);
    expect(await core.sshHostKey(), 'SHA256:test');
    expect(await core.traffic(), (
      up: 10,
      down: 20,
      totalUp: 10,
      totalDown: 20,
    ));
    expect(await core.traffic(), (
      up: 10,
      down: 20,
      totalUp: 20,
      totalDown: 40,
    ));
    expect((await core.myIp('https://example.test'))['ip'], '127.0.0.1');
    await core.stop();
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => e['state']), [
      'connected',
      'disconnecting',
      'disconnected',
    ]);
    await subscription.cancel();
  });

  test('surfaces core startup errors', () async {
    final process = _CoreProcess(failStart: true);
    late List<String> arguments;
    final core = WindowsCore.forTesting(directory.path, (
      executable,
      args, {
      workingDirectory,
    }) async {
      arguments = args;
      return process;
    });
    await expectLater(
      core.start({}, proxyOnly: false, verify: false),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'bad config'),
      ),
    );
    expect(arguments, isEmpty);
    expect(await process.exitCode, 0);
  });

  test('runs scanner and delivers its final results', () async {
    final process = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async => process,
    );
    final result = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    expect(await result, {
      'type': 'done',
      'results': [
        {'ip': '192.0.2.1', 'httpMillis': 12.0},
      ],
    });
    expect(process.commands.map((command) => command['method']), [
      'scannerStart',
      'scannerPoll',
    ]);
    expect(await process.exitCode, 0);
  });

  test('loads scanner CIDRs using a temporary process', () async {
    final process = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async => process,
    );
    expect(await core.scannerCidrs(), '192.0.2.0/24\n');
    expect(await process.exitCode, 0);
  });

  test('controls scanner and prevents connection while it is active', () async {
    final process = _CoreProcess(controlledScanner: true);
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async => process,
    );
    final event = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    await expectLater(
      core.start({}, proxyOnly: true, verify: false),
      throwsA(isA<StateError>()),
    );
    await core.scannerControl('scannerPause');
    await core.scannerControl('scannerResume');
    await core.scannerControl('scannerStop');
    expect((await event)['type'], 'stopped');
    expect(
      process.commands.map((command) => command['method']),
      containsAllInOrder([
        'scannerStart',
        'scannerPause',
        'scannerResume',
        'scannerStop',
      ]),
    );
    expect(await process.exitCode, 0);
  });

  test('starting a scan disconnects the active VPN first', () async {
    final vpn = _CoreProcess();
    final scanner = _CoreProcess();
    var launchCount = 0;
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          launchCount++ == 0 ? vpn : scanner,
    );
    final events = <Map<String, Object?>>[];
    final subscription = core.events.listen(events.add);
    await core.start({}, proxyOnly: true, verify: false);
    final result = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    await result;
    await Future<void>.delayed(Duration.zero);
    expect(vpn.commands.map((command) => command['method']), ['start', 'stop']);
    expect(events.map((event) => event['state']), [
      'connected',
      'disconnecting',
      'disconnected',
    ]);
    await subscription.cancel();
  });

  test('starts a chained Psiphon exit before verification', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    await core.start(
      {},
      proxyOnly: true,
      verify: true,
      exit: const WindowsExitOptions(
        name: 'psiphon',
        direct: false,
        region: 'US',
        psiphonConfig: {
          'LimitTunnelProtocols': ['FRONTED-MEEK-OSSH'],
        },
      ),
    );
    expect(vpn.commands.single['verify'], isFalse);
    final config = jsonDecode(
      await File(
        '${directory.path}${Platform.pathSeparator}BPB VPN'
        '${Platform.pathSeparator}psiphon${Platform.pathSeparator}config.json',
      ).readAsString(),
    ) as Map;
    expect(config['UpstreamProxyURL'], 'socks5://127.0.0.1:10828');
    expect(config['BpbSocksListen'], '127.0.0.1:10829');
    expect(config['EgressRegion'], 'US');
    expect(config['LimitTunnelProtocols'], ['FRONTED-MEEK-OSSH']);
    exit.line('{"event":"ready"}');
    await connected.timeout(const Duration(seconds: 2));
    expect(vpn.commands.map((e) => e['method']), ['start', 'delay']);
    await core.stop();
    expect(vpn.commands.last['method'], 'stop');
  });

  test('stops an exit while it is connecting', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final events = <Map<String, Object?>>[];
    final subscription = core.events.listen(events.add);
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: true),
    );
    await core.stop();
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => e['state']), [
      'connecting',
      'disconnecting',
      'disconnected',
    ]);
    expect(events.last['error'], isNull);
    expect(await exit.exitCode, 0);
    await subscription.cancel();
  });

  test('reports an unexpected Tor exit and stops the core', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    final disconnected = core.events.firstWhere(
      (e) => e['state'] == 'disconnected',
    );
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'tor', direct: true),
    );
    final config = await File(
      '${directory.path}${Platform.pathSeparator}BPB VPN'
      '${Platform.pathSeparator}tor${Platform.pathSeparator}torrc',
    ).readAsString();
    expect(config, contains('SocksPort 127.0.0.1:10829'));
    expect(config, isNot(contains('Socks5Proxy')));
    exit.line('[notice] Bootstrapped 100% (done): Done');
    await connected.timeout(const Duration(seconds: 2));
    exit.finish(1);
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], contains('tor stopped'));
    expect(vpn.commands.last['method'], 'stop');
  });

  test(
    'records exit and core logs and can clear them while connected',
    () async {
      final vpn = _CoreProcess();
      final exit = _ExitProcess();
      final core = WindowsCore.forTesting(
        directory.path,
        (executable, args, {workingDirectory}) async =>
            executable.endsWith('bpb-core.exe') ? vpn : exit,
      );
      await core.start(
        {
          'log': {'loglevel': 'warning'},
        },
        proxyOnly: true,
        verify: false,
        exit: const WindowsExitOptions(name: 'tor', direct: true),
      );
      final config = vpn.commands.single['config'] as Map;
      final log = config['log'] as Map;
      expect(log['loglevel'], 'warning');
      expect(log['access'], log['error']);
      expect(log['error'], endsWith('xray.log'));
      vpn.stderrLine('core warning');
      exit.line('[warn] transport failed');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await core.readLog('xray'), contains('core warning'));
      expect(await core.readLog('tor'), contains('[warn] transport failed'));
      expect((await core.logSizes())['tor'], greaterThan(0));
      await core.clearLog();
      expect(await core.readLog('tor'), isEmpty);
      exit.line('[notice] retrying');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await core.stop();
      expect(await core.readLog('tor'), contains('[notice] retrying'));
      final reopened = WindowsLogs(directory.path);
      expect(await reopened.read('tor'), contains('[notice] retrying'));
    },
  );

  test(
    'returns a bounded whole-line log tail and rejects unknown names',
    () async {
      final logs = WindowsLogs(directory.path);
      await logs.clear();
      logs.append('tor', '${'a' * 70000}\nlast line\n');
      expect(await logs.read('tor'), 'last line\n');
      await logs.clear();
      logs.append('tor', 'b' * 70000);
      expect((await logs.read('tor')).length, 64 * 1024);
      await expectLater(logs.read('../other'), throwsArgumentError);
    },
  );

  test('reports exit startup errors and stops the core', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final disconnected = core.events.firstWhere(
      (event) => event['state'] == 'disconnected',
    );
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: false),
    );
    exit.line('{"event":"error","message":"bad Psiphon config"}');
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], 'bad Psiphon config');
    expect(vpn.commands.last['method'], 'stop');
  });

  test('records exit configuration errors in its log', () async {
    final vpn = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async => vpn,
    );
    await expectLater(
      core.start(
        {},
        proxyOnly: true,
        verify: false,
        exit: const WindowsExitOptions(
          name: 'tor',
          direct: true,
          torBridge: 'custom',
        ),
      ),
      throwsStateError,
    );
    expect(await core.readLog('tor'), contains('Invalid Tor bridges'));
  });

  test('cleans up an exit launched after the core dies', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final launching = Completer<void>();
    final launched = Completer<Process>();
    final core = WindowsCore.forTesting(directory.path, (
      executable,
      args, {
      workingDirectory,
    }) async {
      if (executable.endsWith('bpb-core.exe')) return vpn;
      launching.complete();
      return launched.future;
    });
    final start = core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: true),
    );
    await launching.future;
    vpn.kill();
    await Future<void>.delayed(Duration.zero);
    launched.complete(exit);
    await expectLater(start, throwsStateError);
    expect(await exit.exitCode, 0);
    await vpn.stdin.close();
  });

  test('reports an exit that dies immediately after launch', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess()..finish(1);
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final disconnected = core.events.firstWhere(
      (event) => event['state'] == 'disconnected',
    );
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: true),
    );
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], contains('psiphon stopped'));
    expect(vpn.commands.last['method'], 'stop');
  });

  test('stops the exit when the core dies unexpectedly', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    final disconnected = core.events.firstWhere(
      (event) => event['state'] == 'disconnected',
    );
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: true),
    );
    vpn.kill();
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], contains('Windows core exited'));
    expect(await exit.exitCode.timeout(const Duration(seconds: 2)), 0);
    await vpn.stdin.close();
  });

  test('configures chained Tor to use the Xray upstream', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
    );
    await core.start(
      {},
      proxyOnly: true,
      verify: false,
      exit: const WindowsExitOptions(
        name: 'tor',
        direct: false,
        region: 'DE',
        torBridge: 'custom',
        torCustomBridges: ['ignored'],
      ),
    );
    final config = await File(
      '${directory.path}${Platform.pathSeparator}BPB VPN'
      '${Platform.pathSeparator}tor${Platform.pathSeparator}torrc',
    ).readAsString();
    expect(config, contains('Socks5Proxy 127.0.0.1:10828'));
    expect(config, contains('ExitNodes {de}'));
    expect(config, isNot(contains('UseBridges')));
    await core.stop();
  });

  test(
    'starts Tor bridge transport relative to its working directory',
    () async {
      final vpn = _CoreProcess();
      final exit = _ExitProcess();
      String? workingDir;
      final core = WindowsCore.forTesting(directory.path, (
        executable,
        args, {
        workingDirectory,
      }) async {
        if (executable.endsWith('bpb-core.exe')) return vpn;
        workingDir = workingDirectory;
        return exit;
      });
      final disconnected = core.events.firstWhere(
        (event) => event['state'] == 'disconnected',
      );
      await core.start(
        {},
        proxyOnly: true,
        verify: false,
        exit: const WindowsExitOptions(
          name: 'tor',
          direct: true,
          torBridge: 'obfs4',
        ),
      );
      final config = await File(
        '${directory.path}${Platform.pathSeparator}BPB VPN'
        '${Platform.pathSeparator}tor${Platform.pathSeparator}torrc',
      ).readAsString();
      expect(workingDir, endsWith('pluggable_transports'));
      expect(config, contains(r'exec .\lyrebird.exe'));
      exit.line('[warn] Managed proxy at example failed at launch.');
      final event = await disconnected.timeout(const Duration(seconds: 2));
      expect(event['error'], contains('transport failed to start'));
      expect(await core.readLog('tor'), contains('failed at launch'));
    },
  );

  test('rejects direct exits in VPN mode before launching the core', () async {
    var launched = false;
    final core = WindowsCore.forTesting(directory.path, (
      executable,
      args, {
      workingDirectory,
    }) async {
      launched = true;
      return _CoreProcess();
    });
    await expectLater(
      core.start(
        {},
        proxyOnly: false,
        verify: false,
        exit: const WindowsExitOptions(name: 'tor', direct: true),
      ),
      throwsUnsupportedError,
    );
    expect(launched, isFalse);
  });

  for (final name in ['tor', 'psiphon']) {
    test('experimental VPN routes $name and app processes directly', () async {
      final vpn = _CoreProcess();
      final exit = _ExitProcess();
      final core = WindowsCore.forTesting(
        directory.path,
        (executable, args, {workingDirectory}) async =>
            executable.endsWith('bpb-core.exe') ? vpn : exit,
        experimentalProcessBypass: true,
      );
      final originalRules = [
        {
          'inboundTag': ['tun', 'mixed-in'],
          'port': 53,
          'outboundTag': 'dns-out',
        },
        {'network': 'udp', 'outboundTag': 'block'},
      ];
      final config = {
        'routing': {'domainStrategy': 'AsIs', 'rules': originalRules},
      };
      final connected = core.events.firstWhere(
        (e) => e['state'] == 'connected',
      );
      await core.start(
        config,
        proxyOnly: false,
        verify: false,
        exit: WindowsExitOptions(name: name, direct: true),
      );
      final routed = vpn.commands.single['config'] as Map;
      expect(
        routed['routing'],
        core.prepareConfig(config, proxyOnly: false)['routing'],
      );
      final routing = routed['routing'] as Map;
      final rules = routing['rules'] as List;
      expect(rules.first, {
        'inboundTag': ['tun-in'],
        'process': [
          '${directory.resolveSymbolicLinksSync().replaceAll(r'\', '/')}/',
        ],
        'outboundTag': 'direct',
      });
      expect(rules.skip(1).toList(), originalRules);
      expect(config['routing']!['rules'], same(originalRules));
      exit.line(
        name == 'tor'
            ? '[notice] Bootstrapped 100% (done): Done'
            : '{"event":"ready"}',
      );
      await connected.timeout(const Duration(seconds: 2));
      await core.stop();
    });
  }

  test('Windows process routing is enabled by default', () {
    final config = {
      'routing': {'rules': <Object>[]},
    };
    final routed = WindowsCore.instance.prepareConfig(config, proxyOnly: false);
    final routing = routed['routing'] as Map;
    expect((routing['rules'] as List).first, {
      'inboundTag': ['tun-in'],
      'process': [
        '${File(Platform.resolvedExecutable).parent.resolveSymbolicLinksSync().replaceAll(r'\', '/')}/',
      ],
      'outboundTag': 'direct',
    });
  });

  test('experimental routing leaves proxy mode unchanged', () async {
    final vpn = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async => vpn,
      experimentalProcessBypass: true,
    );
    final config = {
      'routing': {
        'rules': [
          {'outboundTag': 'proxy'},
        ],
      },
    };
    await core.start(config, proxyOnly: true, verify: false);
    expect(vpn.commands.single['config']['routing'], config['routing']);
    await core.stop();
  });

  test('experimental routing preserves the chained exit upstream', () async {
    final vpn = _CoreProcess();
    final exit = _ExitProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async =>
          executable.endsWith('bpb-core.exe') ? vpn : exit,
      experimentalProcessBypass: true,
    );
    await core.start(
      {
        'routing': {
          'rules': [
            {
              'inboundTag': ['psiphon-in'],
              'outboundTag': 'proxy',
            },
          ],
        },
      },
      proxyOnly: false,
      verify: false,
      exit: const WindowsExitOptions(name: 'psiphon', direct: false),
    );
    final rules = vpn.commands.single['config']['routing']['rules'] as List;
    expect(rules.first['inboundTag'], ['tun-in']);
    expect(rules.last, {
      'inboundTag': ['psiphon-in'],
      'outboundTag': 'proxy',
    });
    final exitConfig = jsonDecode(
      await File(
        '${directory.path}${Platform.pathSeparator}BPB VPN'
        '${Platform.pathSeparator}psiphon${Platform.pathSeparator}config.json',
      ).readAsString(),
    ) as Map;
    expect(exitConfig['UpstreamProxyURL'], 'socks5://127.0.0.1:10828');
    await core.stop();
  });

  test('experimental VPN rejects missing routing before launching', () async {
    var launched = false;
    final core = WindowsCore.forTesting(directory.path, (
      executable,
      args, {
      workingDirectory,
    }) async {
      launched = true;
      return _CoreProcess();
    }, experimentalProcessBypass: true);
    await expectLater(
      core.start({}, proxyOnly: false, verify: false),
      throwsA(isA<StateError>()),
    );
    expect(launched, isFalse);
  });
}
