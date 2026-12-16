import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/core/controlled_launch.dart';
import 'package:bpb/services/core/core.dart';
import 'package:bpb/services/windows/core.dart';
import 'package:bpb/services/windows/logs.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Windows core process: answers the core's JSON API on stdin and stdout.
class _CoreProcess extends Fake implements Process {
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();
  final commands = <Map<String, dynamic>>[];
  final bool failStart;
  final bool controlledScanner;
  bool scannerStopped = false;
  Map<String, dynamic>? initParams;
  Map<String, dynamic>? startParams;
  final vpnEvents = <Map<String, dynamic>>[];
  /// While set and not completed, `xray.myip` / `vpn.stop` are not answered.
  Completer<void>? myIpGate;
  Completer<void>? stopGate;
  final _pollWaiters = <Completer<void>>[];
  late final IOSink _stdin = IOSink(_input.sink);

  _CoreProcess({this.failStart = false, this.controlledScanner = false}) {
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) async {
          final command = Map<String, dynamic>.from(jsonDecode(line) as Map);
          commands.add(command);
          final id = command['id'];
          final method = command['method'] as String;
          if (method == 'scanner.stop') scannerStopped = true;
          if (method == 'events.poll' && controlledScanner) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          final response = await _reply(id, method, command['params']);
          // Drop responses that finish after the fake process has closed.
          if (!_output.isClosed) {
            _output.add(utf8.encode('${jsonEncode(response)}\n'));
          }
        }, onDone: () {
          _output.close();
          _error.close();
          if (!_exit.isCompleted) _exit.complete(0);
        });
  }

  void pushVpn(Map<String, dynamic> event) {
    vpnEvents.add(event);
    for (final waiter in List<Completer<void>>.from(_pollWaiters)) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _pollWaiters.clear();
  }

  Future<Map<String, dynamic>> _reply(
    Object? id,
    String method,
    dynamic params,
  ) async {
    switch (method) {
      case 'core.init':
        initParams = Map<String, dynamic>.from(params as Map);
        return {'id': id, 'success': true, 'data': {}};
      case 'vpn.start':
        if (failStart) {
          return {'id': id, 'success': false, 'error': 'bad config'};
        }
        startParams = Map<String, dynamic>.from(params as Map);
        return {'id': id, 'success': true, 'data': {}};
      case 'vpn.poll':
        if (vpnEvents.isEmpty) {
          final timeoutMs = (params as Map?)?['timeoutMs'] as int? ?? 1000;
          final waiter = Completer<void>();
          _pollWaiters.add(waiter);
          await waiter.future.timeout(
            Duration(milliseconds: timeoutMs < 100 ? timeoutMs : 100),
            onTimeout: () {},
          );
          _pollWaiters.remove(waiter);
        }
        final events = List<Map<String, dynamic>>.from(vpnEvents);
        vpnEvents.clear();
        return {'id': id, 'success': true, 'data': {'events': events}};
      case 'xray.myip':
        await myIpGate?.future;
      case 'vpn.stop':
        await stopGate?.future;
        pushVpn({'state': 'disconnecting'});
        pushVpn({'state': 'disconnected'});
        return {'id': id, 'success': true, 'data': {}};
    }

    return _otherReply(id, method);
  }

  Map<String, dynamic> _otherReply(Object? id, String method) => switch (method) {
    'xray.delay' => {
      'id': id,
      'success': true,
      'data': {'delay': 12},
    },
    'xray.traffic' => {
      'id': id,
      'success': true,
      'data': {'proxyUp': 10, 'proxyDown': 20},
    },
    'ssh.hostKey' => {
      'id': id,
      'success': true,
      'data': {'hostKey': 'SHA256:test'},
    },
    'geo.cidrs' => {
      'id': id,
      'success': true,
      'data': {'cidrs': '192.0.2.0/24\n'},
    },
    'scanner.start' ||
    'scanner.stop' ||
    'scanner.pause' ||
    'scanner.resume' => {'id': id, 'success': true, 'data': {}},
    'events.poll' => {
      'id': id,
      'success': true,
      'data': {
        'event': (!controlledScanner || scannerStopped)
            ? {
                'type': scannerStopped ? 'stopped' : 'done',
                'results': [
                  {'ip': '192.0.2.1', 'httpMillis': 12.0},
                ],
              }
            : null,
      },
    },
    'xray.myip' => {
      'id': id,
      'success': true,
      'data': {'ip': '127.0.0.1', 'country_code': 'US'},
    },
    _ => {'id': id, 'success': false, 'error': 'unexpected command: $method'},
  };

  void stderrLine(String line) {
    // Drop stderr lines emitted after the fake process has closed.
    if (!_error.isClosed) _error.add(utf8.encode('$line\n'));
  }

  Iterable<String> get methods => commands.map((c) => c['method'] as String);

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
    _closeStdin();
    return true;
  }

  void _closeStdin() {
    try {
      unawaited(_stdin.close());
    } on StateError {
      // Ignore close while a flush is in progress; the fake process is gone.
    }
  }
}

void main() {
  late Directory directory;

  String path(String name) => '${directory.path}${Platform.pathSeparator}$name';

  PsiphonLaunch psiphonLaunch({bool direct = false}) => PsiphonLaunch(
    binary: path('bpb-psiphon.exe'),
    dataDir: path('psiphon'),
    direct: direct,
    config: const {'DataRootDirectory': 'X', 'EgressRegion': 'US'},
  );

  TorLaunch torLaunch({bool direct = false, String? workingDir}) => TorLaunch(
    binary: path('tor.exe'),
    dataDir: path('tor'),
    direct: direct,
    torrc: 'SocksPort 10829',
    controlPort: 10831,
    cookiePath: path('cookie'),
    workingDir: workingDir,
  );

  WindowsCore coreWith(
    _CoreProcess process, {
    bool experimentalProcessBypass = false,
  }) => WindowsCore.forTesting(
    directory.path,
    (executable, args, {workingDirectory}) async => process,
    experimentalProcessBypass: experimentalProcessBypass,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bpb-windows-core-');
    for (final name in [
      'bpb.exe',
      'bpb-core.exe',
      'geoip.dat',
      'geosite.dat',
      'wintun.dll',
    ]) {
      await File(path(name)).writeAsBytes(const []);
    }
  });

  tearDown(() async {
    // Late log writes keep files open on Windows (errno 32), so deletion is retried.
    for (var attempt = 1; ; attempt++) {
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  test('starts and stops the core process', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    final states = <String>[];
    final sub = core.events.listen((e) => states.add(e['state'] as String));

    await core.start({}, proxyOnly: true, verify: false);
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    await Future<void>.delayed(Duration.zero);
    await core.stop();

    expect(process.methods, containsAllInOrder(['core.init', 'vpn.start', 'vpn.stop']));
    expect(process.initParams?['assetDir'], directory.path);
    expect(process.initParams?['logDir'], '${directory.path}${Platform.pathSeparator}BPB VPN');
    expect(
      states,
      containsAllInOrder(['connecting', 'connected', 'disconnecting', 'disconnected']),
    );
    await sub.cancel();
  });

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
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start(
      {'outbounds': []},
      proxyOnly: true,
      verify: true,
      sshConfig: '{"host":"example"}',
    );
    expect(arguments, isEmpty);
    expect(process.startParams?['ssh'], {'host': 'example'});
    expect(process.startParams?['verify'], isTrue);
    expect(process.startParams?['tunFd'], 0);
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    expect(await core.measureDelay(), 12);
    expect(await core.sshHostKey(), 'SHA256:test');
    expect(await core.traffic(), (up: 10, down: 20, totalUp: 10, totalDown: 20));
    expect(await core.traffic(), (up: 10, down: 20, totalUp: 20, totalDown: 40));
    expect((await core.myIp('https://example.test'))['ip'], '127.0.0.1');
    await core.stop();
    await Future<void>.delayed(Duration.zero);
    expect(
      states,
      containsAllInOrder(['connected', 'disconnecting', 'disconnected']),
    );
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
        isA<CoreException>().having((e) => e.message, 'message', 'bad config'),
      ),
    );
    expect(arguments, isEmpty);
    expect(await process.exitCode, 0);
  });

  test('runs scanner and delivers its final results', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    final result = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    expect(await result, {
      'type': 'done',
      'results': [
        {'ip': '192.0.2.1', 'httpMillis': 12.0},
      ],
    });
    expect(process.methods, ['core.init', 'scanner.start', 'events.poll']);
    expect(await process.exitCode, 0);
  });

  test('loads scanner CIDRs using a temporary process', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    expect(await core.scannerCidrs(), '192.0.2.0/24\n');
    expect(await process.exitCode, 0);
  });

  test('controls scanner and prevents connection while it is active', () async {
    final process = _CoreProcess(controlledScanner: true);
    final core = coreWith(process);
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
      process.methods,
      containsAllInOrder([
        'core.init',
        'scanner.start',
        'scanner.pause',
        'scanner.resume',
        'scanner.stop',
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
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start({}, proxyOnly: true, verify: false);
    vpn.pushVpn({'state': 'connected', 'connectedAt': 1});
    final result = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    await result;
    await Future<void>.delayed(Duration.zero);
    expect(vpn.methods, containsAllInOrder(['core.init', 'vpn.start', 'vpn.stop']));
    expect(
      states,
      containsAllInOrder(['connected', 'disconnecting', 'disconnected']),
    );
    await subscription.cancel();
  });

  test('stops the connection when the core dies unexpectedly', () async {
    final vpn = _CoreProcess();
    final core = coreWith(vpn);
    final disconnected = core.events.firstWhere((e) => e['state'] == 'disconnected');
    await core.start({}, proxyOnly: true, verify: false);
    vpn.kill();
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], isNotNull);
    await vpn.stdin.close();
  });

  test('reads, sizes and clears the log files the core writes', () async {
    final vpn = _CoreProcess();
    final core = coreWith(vpn);
    final config = {'log': {'loglevel': 'warning'}};
    await core.start(config, proxyOnly: true, verify: false);
    expect(vpn.startParams!['config'], config);   // the app no longer changes the log section
    final logDir = WindowsLogs(directory.path).directoryPath;
    await Directory(logDir).create(recursive: true);   // the real core creates it
    await File('$logDir${Platform.pathSeparator}xray.log').writeAsString('core warning');
    await File('$logDir${Platform.pathSeparator}tor.log').writeAsString('[warn] transport failed');
    expect(await core.readLog('xray'), contains('core warning'));
    expect(await core.readLog('tor'), contains('[warn] transport failed'));
    expect((await core.logSizes())['tor'], greaterThan(0));
    await core.clearLog();
    expect(await core.readLog('tor'), isEmpty);
    expect(await core.logSizes(), {'xray': 0, 'tor': 0, 'psiphon': 0});
    await core.stop();
  });

  test('returns a bounded whole-line log tail and rejects unknown names', () async {
    final logs = WindowsLogs(directory.path);
    await logs.clear();
    await File('${logs.directoryPath}${Platform.pathSeparator}tor.log').writeAsString('${'a' * 70000}\nlast line\n');
    expect(await logs.read('tor'), 'last line\n');
    await logs.clear();
    await File('${logs.directoryPath}${Platform.pathSeparator}tor.log').writeAsString('b' * 70000);
    expect((await logs.read('tor')).length, 64 * 1024);
    await expectLater(logs.read('../other'), throwsArgumentError);
  });

  test('rejects direct controlled cores in VPN mode before launching the core', () async {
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
      core.start({}, proxyOnly: false, verify: false, controlled: torLaunch(direct: true)),
      throwsUnsupportedError,
    );
    expect(launched, isFalse);
  });

  for (final name in ['tor', 'psiphon']) {
    test('experimental VPN routes $name and app processes directly', () async {
      final vpn = _CoreProcess();
      final core = coreWith(vpn, experimentalProcessBypass: true);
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
      final connected = core.events.firstWhere((e) => e['state'] == 'connected');
      await core.start(
        config,
        proxyOnly: false,
        verify: false,
        controlled: name == 'tor'
            ? torLaunch(direct: true)
            : psiphonLaunch(direct: true),
      );
      final routed = vpn.startParams!['config'] as Map;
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
      vpn.pushVpn({'state': 'connected', 'connectedAt': 1});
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
    final core = coreWith(vpn, experimentalProcessBypass: true);
    final config = {
      'routing': {
        'rules': [
          {'outboundTag': 'proxy'},
        ],
      },
    };
    await core.start(config, proxyOnly: true, verify: false);
    expect(
      vpn.startParams!['config']['routing'],
      config['routing'],
    );
    await core.stop();
  });

  test('experimental routing preserves the chained exit upstream', () async {
    final vpn = _CoreProcess();
    final core = coreWith(vpn, experimentalProcessBypass: true);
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
      controlled: psiphonLaunch(),
    );
    final rules = vpn.startParams!['config']['routing']['rules'] as List;
    expect(rules.first['inboundTag'], ['tun-in']);
    expect(rules.last, {
      'inboundTag': ['psiphon-in'],
      'outboundTag': 'proxy',
    });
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

  test('vpn.start gets the routed config, ssh and the exit parameters without its name', () async {
    final torProcess = _CoreProcess();
    final torCore = coreWith(torProcess);
    final tor = torLaunch();
    await torCore.start(
      {'outbounds': []},
      proxyOnly: true,
      verify: true,
      sshConfig: '{"host":"example"}',
      controlled: tor,
    );
    final torParams = torProcess.startParams!;
    expect(torParams['config'], {'outbounds': []});
    expect(torParams['ssh'], {'host': 'example'});
    expect(torParams['verify'], isTrue);
    expect(torParams['tor'], tor.toJson()..remove('name'));
    expect(torParams.containsKey('psiphon'), isFalse);
    expect(torParams.containsKey('name'), isFalse);
    await torCore.stop();

    final psiphonProcess = _CoreProcess();
    final psiphonCore = coreWith(psiphonProcess);
    final psiphon = psiphonLaunch();
    await psiphonCore.start(
      {'outbounds': []},
      proxyOnly: true,
      verify: false,
      controlled: psiphon,
    );
    final psiphonParams = psiphonProcess.startParams!;
    expect(psiphonParams['psiphon'], psiphon.toJson()..remove('name'));
    expect(psiphonParams.containsKey('tor'), isFalse);
    expect(psiphonParams.containsKey('ssh'), isFalse);
    expect(psiphonParams['verify'], isFalse);
    expect(psiphonParams.containsKey('name'), isFalse);
    await psiphonCore.stop();
  });

  test('forwards the core events in order with detail and connectedAt', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    final collected = <Map<String, dynamic>>[];
    final subscription = core.events.listen(collected.add);
    await core.start({}, proxyOnly: true, verify: false);
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    process.pushVpn({'state': 'connecting', 'detail': 'Starting Tor… 50%'});
    process.pushVpn({'state': 'connected', 'connectedAt': 1700000000000});
    await connected.timeout(const Duration(seconds: 2));
    expect(
      collected,
      containsAllInOrder([
        {'state': 'connecting', 'detail': 'Starting Tor… 50%'},
        {'state': 'connected', 'connectedAt': 1700000000000},
      ]),
    );
    await core.stop();
    await subscription.cancel();
  });

  test('a failing connection ends with disconnected and an error and closes the core', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    await core.start({}, proxyOnly: true, verify: false);
    final ended = core.events.firstWhere((e) => e['state'] == 'disconnected');
    process.pushVpn({'state': 'disconnected', 'error': 'dial failed'});
    final event = await ended.timeout(const Duration(seconds: 2));
    expect(event['error'], 'dial failed');
    expect(await process.exitCode.timeout(const Duration(seconds: 2)), 0);
    expect(process.methods, isNot(contains('vpn.stop')));
  });

  test('stop returns and ends the core even while the connection is still connecting', () async {
    final process = _CoreProcess();
    final core = coreWith(process);
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start({}, proxyOnly: true, verify: false);
    process.pushVpn({'state': 'connecting'});
    await core.stop().timeout(const Duration(seconds: 5));
    expect(process.methods, contains('vpn.stop'));
    expect(await process.exitCode.timeout(const Duration(seconds: 2)), 0);
    expect(states.last, 'disconnected');
    await subscription.cancel();
  });

  test('a second start stops the first connection through vpn.stop and keeps the core', () async {
    var launches = 0;
    final process = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async {
        launches++;
        return process;
      },
    );
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start({}, proxyOnly: true, verify: false);
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    await connected.timeout(const Duration(seconds: 2));
    await core.start({}, proxyOnly: true, verify: false);
    expect(launches, 1);
    expect(process.methods.where((m) => m == 'core.init'), hasLength(1));
    expect(process.methods, containsAllInOrder(['vpn.start', 'vpn.stop', 'vpn.start']));
    expect(states, isNot(contains('disconnected')));
    expect(states.last, 'connecting');
    await core.stop();
    await subscription.cancel();
  });

  test('stop shows disconnecting at once and does not wait for a slow exit-IP lookup', () async {
    final process = _CoreProcess()..myIpGate = Completer<void>();
    final core = coreWith(process);
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start({}, proxyOnly: true, verify: false);
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    await connected.timeout(const Duration(seconds: 2));

    final lookup = core.myIp('https://example.test');
    final lookupEnded = expectLater(lookup, throwsA(anything));
    await Future<void>.delayed(const Duration(milliseconds: 50)); // the request is in flight
    final stopped = core.stop();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(states, contains('disconnecting'));
    await stopped.timeout(const Duration(seconds: 5));
    expect(states.last, 'disconnected');
    await lookupEnded;
    process.myIpGate!.complete();
    await subscription.cancel();
  });

  test('events that come after a stop was asked for do not undo it', () async {
    final process = _CoreProcess()..stopGate = Completer<void>();
    final core = coreWith(process);
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    await core.start({}, proxyOnly: true, verify: false);
    final connected = core.events.firstWhere((e) => e['state'] == 'connected');
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    await connected.timeout(const Duration(seconds: 2));

    final stopped = core.stop();
    // A connection check that was running when Disconnect was pressed.
    process.pushVpn({'state': 'connecting', 'detail': 'Checking connection…'});
    process.pushVpn({'state': 'connected', 'connectedAt': 1});
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(states.skipWhile((s) => s != 'disconnecting').toList(), ['disconnecting']);

    process.stopGate!.complete();
    await stopped.timeout(const Duration(seconds: 5));
    final after = states.skipWhile((s) => s != 'disconnecting').toList();
    expect(after, isNot(contains('connecting')));
    expect(after, isNot(contains('connected')));
    expect(after.last, 'disconnected');
    await subscription.cancel();
  });

  test('a stop pressed while the core is starting does not connect', () async {
    final process = _CoreProcess();
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        return process;
      },
    );
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    final started = core.start({}, proxyOnly: true, verify: false);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final stopped = core.stop();
    await started.timeout(const Duration(seconds: 5));
    await stopped.timeout(const Duration(seconds: 5));
    expect(process.methods, isNot(contains('vpn.start')));
    expect(states, contains('disconnecting'));
    expect(states.last, 'disconnected');
    await subscription.cancel();
  });

  test('a stop right after a start that has not run yet cancels it', () async {
    var launches = 0;
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async {
        launches++;
        return _CoreProcess();
      },
    );
    final states = <String>[];
    final subscription = core.events.listen((e) => states.add(e['state'] as String));
    final started = core.start({}, proxyOnly: true, verify: false);
    final stopped = core.stop();
    await started.timeout(const Duration(seconds: 5));
    await stopped.timeout(const Duration(seconds: 5));
    expect(launches, 0);
    expect(states, ['disconnecting', 'disconnected']);
    await subscription.cancel();
  });

}