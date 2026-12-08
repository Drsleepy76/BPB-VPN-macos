import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/core/core.dart';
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
            final id = command['id'];
            final method = command['method'];
            if (method == 'scanner.stop') scannerStopped = true;
            if (method == 'events.poll' && controlledScanner) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            final Map<String, dynamic> response = switch (method) {
              'core.init' => {'id': id, 'success': true, 'data': {}},
              'xray.start' when failStart => {
                'id': id,
                'success': false,
                'error': 'bad config',
              },
              'xray.start' => {
                'id': id,
                'success': true,
                'data': {'running': true},
              },
              'xray.stop' => {
                'id': id,
                'success': true,
                'data': {'running': false},
              },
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
              'ssh.start' => {
                'id': id,
                'success': true,
                'data': {'running': true},
              },
              'ssh.stop' => {
                'id': id,
                'success': true,
                'data': {'running': false},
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
              _ => {
                'id': id,
                'success': false,
                'error': 'unexpected command: $method',
              },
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

/// A Tor control port (10831, the exit's) that answers like Tor: the cookie login, the event
/// subscription and the current bootstrap phase.
class _TorControl {
  _TorControl._(this._server);

  final ServerSocket _server;
  final _sockets = <Socket>[];
  final _subscribed = <Socket>[];
  int _progress = 0;

  static Future<_TorControl> bind() async {
    final control = _TorControl._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 10831),
    );
    control._server.listen((socket) {
      control._sockets.add(socket);
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('GETINFO')) {
              socket.write(
                '250-status/bootstrap-phase=NOTICE BOOTSTRAP '
                'PROGRESS=${control._progress} TAG=x SUMMARY="x"\r\n250 OK\r\n',
              );
            } else {
              if (line.startsWith('SETEVENTS')) control._subscribed.add(socket);
              socket.write('250 OK\r\n');
            }
          }, onError: (Object _) {});
    });
    return control;
  }

  void bootstrap(int progress) {
    _progress = progress;
    // Like Tor, events only go to sockets that subscribed.
    for (final socket in _subscribed) {
      socket.write(
        '650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=$progress TAG=x SUMMARY="x"\r\n',
      );
    }
  }

  Future<void> close() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

/// What Tor writes into its data directory once its control port is up.
Future<void> _writeCookie(Directory root) async {
  final sep = Platform.pathSeparator;
  final data = Directory('${root.path}${sep}BPB VPN${sep}tor${sep}data');
  await data.create(recursive: true);
  await File('${data.path}${sep}control_auth_cookie').writeAsBytes(
    List.filled(32, 1),
  );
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
    final sshStart = process.commands.firstWhere((c) => c['method'] == 'ssh.start');
    expect(sshStart['params'], {'host': 'example'});
    final xrayStart = process.commands.firstWhere((c) => c['method'] == 'xray.start');
    expect(xrayStart['params']['verify'], isTrue);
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
        isA<CoreException>().having((e) => e.message, 'message', 'bad config'),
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
      'core.init',
      'scanner.start',
      'events.poll',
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
    final events = <Map<String, Object?>>[];
    final subscription = core.events.listen(events.add);
    await core.start({}, proxyOnly: true, verify: false);
    final result = core.scannerEvents.first;
    await core.startScanner({'protocol': 'vless'});
    await result;
    await Future<void>.delayed(Duration.zero);
    expect(vpn.commands.map((command) => command['method']), [
      'core.init',
      'xray.start',
      'xray.stop',
    ]);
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
    final xrayStart = vpn.commands.singleWhere((c) => c['method'] == 'xray.start');
    expect(xrayStart['params']['verify'], isNull);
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
    expect(vpn.commands.map((e) => e['method']), [
      'core.init',
      'xray.start',
      'xray.delay',
    ]);
    await core.stop();
    expect(vpn.commands.last['method'], 'xray.stop');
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
    final control = await _TorControl.bind();
    addTearDown(control.close);
    final core = WindowsCore.forTesting(
      directory.path,
      (executable, args, {workingDirectory}) async {
        if (executable.endsWith('bpb-core.exe')) return vpn;
        await _writeCookie(directory);
        return exit;
      },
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
    control.bootstrap(100);
    await connected.timeout(const Duration(seconds: 2));
    exit.finish(1);
    final event = await disconnected.timeout(const Duration(seconds: 2));
    expect(event['error'], contains('tor stopped'));
    expect(vpn.commands.last['method'], 'xray.stop');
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
      final config = vpn.commands
          .singleWhere((c) => c['method'] == 'xray.start')['params']['config'] as Map;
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
    expect(vpn.commands.last['method'], 'xray.stop');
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
    expect(vpn.commands.last['method'], 'xray.stop');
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
      final control = name == 'tor' ? await _TorControl.bind() : null;
      addTearDown(() => control?.close());
      final core = WindowsCore.forTesting(
        directory.path,
        (executable, args, {workingDirectory}) async {
          if (executable.endsWith('bpb-core.exe')) return vpn;
          if (control != null) await _writeCookie(directory);
          return exit;
        },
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
      final routed = vpn.commands
          .singleWhere((c) => c['method'] == 'xray.start')['params']['config'] as Map;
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
      if (control != null) {
        control.bootstrap(100);
      } else {
        exit.line('{"event":"ready"}');
      }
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
    expect(
      vpn.commands
          .singleWhere((c) => c['method'] == 'xray.start')['params']['config']['routing'],
      config['routing'],
    );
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
    final rules = vpn.commands
        .singleWhere((c) => c['method'] == 'xray.start')['params']['config']['routing']['rules'] as List;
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
