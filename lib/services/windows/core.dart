import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/core.dart';
import 'exit.dart';
import 'logs.dart';

class WindowsCore {
  WindowsCore._(this._directory, this._startProcess, this._dataRoot)
    : _logs = WindowsLogs(_dataRoot),
      _experimentalProcessBypass = const bool.fromEnvironment(
        'BPB_WINDOWS_EXPERIMENTAL_PROCESS_BYPASS',
        defaultValue: true,
      );

  @visibleForTesting
  WindowsCore.forTesting(
    String directory,
    this._startProcess, {
    String? dataRoot,
    bool? experimentalProcessBypass,
  }) : _directory = directory,
       _dataRoot = dataRoot ?? directory,
       _logs = WindowsLogs(dataRoot ?? directory),
       _experimentalProcessBypass = experimentalProcessBypass ?? false;

  static final instance = WindowsCore._(
    File(Platform.resolvedExecutable).parent.path,
    (executable, arguments, {workingDirectory}) => Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: _exitEnvironment(executable),
    ),
    Platform.environment['LOCALAPPDATA'],
  );

  // WinTun still hijacks dnscache even the process is bypassed in routing.
  static Map<String, String>? _exitEnvironment(String executable) {
    final lower = executable.toLowerCase();
    if (!lower.endsWith('bpb-psiphon.exe') && !lower.endsWith('tor.exe')) {
      return null;
    }
    final existing = Platform.environment['GODEBUG'];
    final godebug = (existing == null || existing.isEmpty)
        ? 'netdns=go'
        : '$existing,netdns=go';
    return {'GODEBUG': godebug};
  }
  final String _directory;
  final CoreProcessStarter _startProcess;
  final String? _dataRoot;
  final WindowsLogs _logs;
  final bool _experimentalProcessBypass;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get events => _events.stream;
  final _scannerEvents = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get scannerEvents => _scannerEvents.stream;

  ProcessCoreTransport? _transport;
  CoreClient? _client;
  int _generation = 0;
  Future<void> _queue = Future.value();
  String _stderr = '';
  int _totalUp = 0;
  int _totalDown = 0;
  bool _scanning = false;
  bool _sshRunning = false;
  WindowsExit? _exit;
  int? _connectedAt;
  Future<void> _exitCleanup = Future.value();

  String _file(String name) => '$_directory${Platform.pathSeparator}$name';

  String get _executable => _file('bpb-core.exe');

  CoreClient _requireClient() {
    final client = _client;
    if (client == null) throw StateError('Windows core is not running.');
    return client;
  }

  Map<String, dynamic> prepareConfig(
    Map<String, dynamic> config, {
    required bool proxyOnly,
  }) {
    if (!_experimentalProcessBypass || proxyOnly) return config;
    final routing = config['routing'];
    if (routing is! Map || routing['rules'] is! List) {
      throw StateError('Windows process routing requires Xray routing rules.');
    }
    final directory = Directory(_directory)
        .resolveSymbolicLinksSync()
        .replaceAll(r'\', '/');
    return {
      ...config,
      'routing': {
        ...Map<String, dynamic>.from(routing),
        'rules': [
          {
            'inboundTag': ['tun-in'],
            'process': [directory.endsWith('/') ? directory : '$directory/'],
            'outboundTag': 'direct',
          },
          ...(routing['rules'] as List),
        ],
      },
    };
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _queue = _queue.then((_) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<void> start(
    Map<String, dynamic> config, {
    required bool proxyOnly,
    required bool verify,
    String? sshConfig,
    WindowsExitOptions? exit,
  }) => _serial(() async {
    if (_scanning) {
      throw StateError('Stop the scanner before connecting.');
    }
    if (exit != null && exit.name != 'tor' && exit.name != 'psiphon') {
      throw StateError('Unknown Windows exit: ${exit.name}');
    }
    if (exit != null &&
        exit.direct &&
        !proxyOnly &&
        !_experimentalProcessBypass) {
      throw UnsupportedError(
        'Direct Tor and Psiphon VPN connections are not yet available on Windows. Use proxy mode.',
      );
    }
    final routedConfig = prepareConfig(config, proxyOnly: proxyOnly);
    final kept = await _restartInPlace(proxyOnly: proxyOnly);
    if (!kept && _transport != null) await _stop();
    await _exitCleanup;
    await _logs.flush();
    await _logs.clear();
    if (!kept) await _launch(proxyOnly: proxyOnly, logOutput: true);
    final gen = _generation;
    final client = _requireClient();
    try {
      final log = routedConfig['log'];
      if (log != null && log is! Map) {
        throw StateError('Invalid Xray log configuration.');
      }
      if (sshConfig != null && sshConfig.isNotEmpty) {
        final decodedSsh = jsonDecode(sshConfig);
        if (decodedSsh is! Map) {
          throw StateError('Invalid SSH configuration.');
        }
        await client.startSsh(Map<String, dynamic>.from(decodedSsh));
        _sshRunning = true;
      }
      final xrayConfig = <String, dynamic>{
        ...routedConfig,
        'log': {
          if (log is Map) ...Map<String, dynamic>.from(log),
          'access': _logs.xrayPath,
          'error': _logs.xrayPath,
        },
      };
      final running = await client.startXray(
        xrayConfig,
        verify: exit == null && verify,
      );
      if (!running) {
        throw StateError('Windows core did not start.');
      }
      if (exit == null) {
        _setConnected();
      } else {
        final root = _dataRoot;
        if (root == null || root.isEmpty) {
          throw StateError('LOCALAPPDATA is required for Windows exit data.');
        }
        WindowsExit? started;
        _logs.append(
          exit.name,
          '[App] Starting ${exit.name}'
          '${exit.direct && exit.name == 'tor' ? ' (${exit.torBridge ?? 'direct'})' : ''}.\n',
        );
        started = await WindowsExit.start(
          options: exit,
          assets: _directory,
          dataRoot: '$root${Platform.pathSeparator}BPB VPN',
          startProcess: _startProcess,
          onLog: (line) => _logs.append(exit.name, line),
          onDetail: (detail) {
            if (started == null || !identical(_exit, started)) return;
            _events.add({
              'state': _connectedAt == null ? 'connecting' : 'connected',
              'connectedAt': ?_connectedAt,
              'detail': detail,
            });
          },
        );
        if (_generation != gen || _transport == null) {
          await started.stop();
          throw StateError('Windows core exited while starting the exit.');
        }
        _exit = started;
        _events.add({
          'state': 'connecting',
          'detail': exit.name == 'tor'
              ? 'Tor · Bootstrapped 0%'
              : 'Psiphon · Finding a server…',
        });
        unawaited(_monitorExit(started, verify: verify));
      }
    } catch (error) {
      _logs.append('xray', '[App] Connection failed: $error\n');
      if (exit != null) {
        _logs.append(exit.name, '[App] Connection failed: $error\n');
      }
      await _close();
      // A restart reported "connecting" without a connect() call to reset the status.
      if (kept) _events.add({'state': 'disconnected', 'error': '$error'});
      rethrow;
    }
  });

  /// Restart with a new config: stops the exit, Xray and SSH but keeps the core process, so
  /// the state goes straight to connecting (no disconnected in between). False when there is
  /// nothing to keep (not running, or it couldn't be stopped cleanly): the caller then does a
  /// full stop and launch.
  Future<bool> _restartInPlace({required bool proxyOnly}) async {
    final client = _client;
    if (_transport == null || client == null) return false;
    if (!proxyOnly && !await File(_file('wintun.dll')).exists()) return false;
    _events.add({'state': 'connecting', 'detail': 'Reconnecting…'});
    try {
      final exit = _exit;
      _exit = null;
      try {
        if (exit != null) await exit.stop();
      } finally {
        if (await client.stopXray()) {
          throw StateError('Windows core did not stop.');
        }
        if (_sshRunning) {
          _sshRunning = false;
          await client.stopSsh();
        }
      }
    } catch (_) {
      return false;
    }
    _connectedAt = null;
    _totalUp = _totalDown = 0;
    _stderr = '';
    return true;
  }

  Future<String> readLog(String name) => _logs.read(name);

  Future<Map<String, int>> logSizes() => _logs.sizes();

  Future<void> clearLog() => _logs.clear();

  void _setConnected() {
    _connectedAt = DateTime.now().millisecondsSinceEpoch;
    _events.add({'state': 'connected', 'connectedAt': _connectedAt});
  }

  Future<void> _monitorExit(WindowsExit exit, {required bool verify}) async {
    try {
      await exit.ready;
      await _serial(() async {
        if (!identical(_exit, exit)) return;
        if (exit.exited) throw StateError('${exit.name} stopped.');
        if (verify) await _requireClient().measureDelay();
        if (exit.exited) throw StateError('${exit.name} stopped.');
        _setConnected();
      });
      final error = await exit.done;
      if (error != null) throw StateError(error);
    } catch (error) {
      await _serial(() async {
        if (!identical(_exit, exit)) return;
        try {
          await _stop(error: error is StateError ? error.message : '$error');
        } catch (_) {
          // _stop reports cleanup failures through the state stream.
        }
      });
    }
  }

  Future<void> _launch({
    required bool proxyOnly,
    bool logOutput = false,
  }) async {
    if (!await File(_executable).exists()) {
      throw StateError('Windows core is missing: $_executable');
    }
    for (final name in [
      'geoip.dat',
      'geosite.dat',
      if (!proxyOnly) 'wintun.dll',
    ]) {
      if (!await File(_file(name)).exists()) {
        throw StateError('Windows core file is missing: $name');
      }
    }
    _stderr = '';
    _totalUp = _totalDown = 0;
    _sshRunning = false;
    final gen = ++_generation;

    final transport = ProcessCoreTransport(
      executablePath: _executable,
      workingDirectory: _directory,
      startProcess: _startProcess,
      onStderr: (text) {
        if (_generation != gen) return;
        if (logOutput) _logs.append('xray', text);
        _stderr += text;
        if (_stderr.length > 16384) {
          _stderr = _stderr.substring(_stderr.length - 16384);
        }
      },
      onExit: (code) => _onUnexpectedExit(gen, code),
    );
    _transport = transport;
    final client = CoreClient(transport);
    _client = client;

    try {
      await transport.ensureStarted();
      await client.init(_directory);
    } catch (_) {
      await _close();
      rethrow;
    }
  }

  Future<void> stop() => _serial(_stop);

  Future<void> _stop({String? error}) async {
    if (_transport == null) {
      await _exitCleanup;
      await _logs.flush();
      return;
    }
    _events.add({'state': 'disconnecting'});
    try {
      try {
        final exit = _exit;
        _exit = null;
        try {
          if (exit != null) await exit.stop();
        } finally {
          final client = _client;
          if (client != null) {
            final running = await client.stopXray();
            if (running) {
              throw StateError('Windows core did not stop.');
            }
            if (_sshRunning) {
              _sshRunning = false;
              await client.stopSsh();
            }
          }
        }
      } finally {
        await _close();
      }
    } catch (failure) {
      _connectedAt = null;
      _events.add({'state': 'disconnected', 'error': '$failure'});
      rethrow;
    }
    _connectedAt = null;
    if (error != null) {
      _logs.append('xray', '[App] Connection stopped: $error\n');
      await _logs.flush();
    }
    _events.add({'state': 'disconnected', 'error': error});
  }

  Future<int> measureDelay() => _serial(() => _requireClient().measureDelay());

  Future<Map<String, dynamic>> myIp(String url) => _serial(() async {
    final res = await _requireClient().myIp(url);
    return res.toJson();
  });

  Future<String> sshHostKey() => _serial(() => _requireClient().sshHostKey());

  Future<({int up, int down, int totalUp, int totalDown})> traffic() =>
      _serial(() async {
        final sample = await _requireClient().traffic();
        _totalUp += sample.proxyUp;
        _totalDown += sample.proxyDown;
        return (
          up: sample.proxyUp,
          down: sample.proxyDown,
          totalUp: _totalUp,
          totalDown: _totalDown,
        );
      });

  Future<String> scannerCidrs() => _serial(() async {
    final temporary = _transport == null;
    if (temporary) await _launch(proxyOnly: true);
    try {
      final cidrs = await _requireClient().geoCidrs('cloudflare');
      if (cidrs.isEmpty) {
        throw StateError('Windows scanner returned no Cloudflare CIDRs.');
      }
      return cidrs;
    } finally {
      if (temporary) await _close();
    }
  });

  Future<void> startScanner(Map<String, dynamic> options) => _serial(() async {
    if (_scanning) throw StateError('Scanner is already running.');
    if (_transport != null) await _stop();
    await _launch(proxyOnly: true);
    final gen = _generation;
    final client = _requireClient();
    try {
      await client.startScanner(options);
      _scanning = true;
      unawaited(_pollScanner(gen, client));
    } catch (_) {
      await _close();
      rethrow;
    }
  });

  Future<void> scannerControl(String method) => _serial(() async {
    if (!_scanning) throw StateError('Scanner is not running.');
    final client = _requireClient();
    switch (method) {
      case 'scannerPause':
        await client.pauseScanner();
      case 'scannerResume':
        await client.resumeScanner();
      case 'scannerStop':
        await client.stopScanner();
      default:
        throw StateError('Unknown scanner control: $method');
    }
  });

  Future<void> _pollScanner(int gen, CoreClient client) async {
    try {
      while (_generation == gen && _scanning) {
        final event = await _serial(() async {
          if (_generation != gen || !_scanning) return null;
          return client.pollEvent(timeoutMs: 1000);
        });
        if (event == null) continue;
        if (event['type'] is! String) {
          throw StateError('Invalid event from Windows scanner.');
        }
        final terminal = ['done', 'stopped', 'error'].contains(event['type']);
        if (terminal) {
          await _serial(() async {
            if (_generation == gen) {
              _scanning = false;
              await _close();
            }
          });
        }
        _scannerEvents.add(event);
        if (terminal) return;
      }
    } catch (error, stack) {
      _scannerEvents.addError(error, stack);
      await _serial(() async {
        if (_generation == gen) {
          _scanning = false;
          await _close();
        }
      });
    }
  }

  void _onUnexpectedExit(int gen, int code) {
    if (_generation != gen) return;
    _transport = null;
    _client = null;
    _sshRunning = false;
    final message = _stderr.trim().isEmpty
        ? 'Windows core exited (code $code).'
        : _stderr.trim();
    final exit = _exit;
    _exit = null;
    _connectedAt = null;
    if (exit != null) {
      _exitCleanup = _finishUnexpectedExit(exit, message);
      unawaited(_exitCleanup);
      return;
    }
    if (_scanning) {
      _scannerEvents.addError(StateError(message));
      _scanning = false;
    } else {
      _events.add({'state': 'disconnected', 'error': message});
    }
  }

  Future<void> _finishUnexpectedExit(WindowsExit exit, String message) async {
    try {
      await exit.stop();
      await _logs.flush();
      _events.add({'state': 'disconnected', 'error': message});
    } catch (error) {
      _events.add({
        'state': 'disconnected',
        'error': '$message; cleanup: $error',
      });
    }
  }

  Future<void> _close() async {
    _generation++;
    final transport = _transport;
    _transport = null;
    _client = null;
    _sshRunning = false;
    if (transport != null) {
      await transport.close();
    }
    await _logs.flush();
  }
}
