import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'windows_exit.dart';
import 'windows_logs.dart';

typedef _StartProcess = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
});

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
    ),
    Platform.environment['LOCALAPPDATA'],
  );
  final String _directory;
  final _StartProcess _startProcess;
  final String? _dataRoot;
  final WindowsLogs _logs;
  final bool _experimentalProcessBypass;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get events => _events.stream;
  final _scannerEvents = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get scannerEvents => _scannerEvents.stream;

  Process? _process;
  Completer<Map<String, dynamic>>? _pending;
  Future<void> _queue = Future.value();
  bool _closing = false;
  String _stderr = '';
  int _totalUp = 0;
  int _totalDown = 0;
  bool _scanning = false;
  WindowsExit? _exit;
  int? _connectedAt;
  Future<void> _stderrDrained = Future.value();
  Future<void> _exitCleanup = Future.value();

  String _file(String name) => '$_directory${Platform.pathSeparator}$name';

  String get _executable => _file('bpb-core.exe');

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
    if (_process != null) await _stop();
    await _exitCleanup;
    await _stderrDrained;
    await _logs.flush();
    await _logs.clear();
    await _launch(proxyOnly: proxyOnly, logOutput: true);
    try {
      final log = routedConfig['log'];
      if (log != null && log is! Map) {
        throw StateError('Invalid Xray log configuration.');
      }
      final result = await _request({
        'method': 'start',
        'config': {
          ...routedConfig,
          'log': {
            if (log is Map) ...Map<String, dynamic>.from(log),
            'access': _logs.xrayPath,
            'error': _logs.xrayPath,
          },
        },
        'assetDir': _directory,
        'verify': exit == null && verify,
        'ssh': ?sshConfig,
      });
      if (result['state'] != 'connected') {
        throw StateError('Windows core did not start.');
      }
      if (exit == null) {
        _setConnected();
      } else {
        final root = _dataRoot;
        if (root == null || root.isEmpty) {
          throw StateError('LOCALAPPDATA is required for Windows exit data.');
        }
        final coreProcess = _process;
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
        if (coreProcess == null || !identical(_process, coreProcess)) {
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
      rethrow;
    }
  });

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
        if (verify) await _request({'method': 'delay'});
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
    _closing = false;
    final process = await _startProcess(
      _executable,
      const [],
      workingDirectory: _directory,
    );
    _process = process;
    final stderrDone = Completer<void>();
    _stderrDrained = stderrDone.future;
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (text) {
            if (logOutput) _logs.append('xray', text);
            _stderr += text;
            if (_stderr.length > 16384) {
              _stderr = _stderr.substring(_stderr.length - 16384);
            }
          },
          onDone: stderrDone.complete,
          onError: (Object error, StackTrace stack) {
            if (logOutput) {
              _logs.append('xray', '[App] Core output error: $error\n');
            }
            if (!stderrDone.isCompleted) stderrDone.complete();
            _onOutputError(error, stack);
          },
          cancelOnError: true,
        );
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onResponse, onError: _onOutputError);
    unawaited(process.exitCode.then((code) => _onExit(process, code)));
  }

  Future<void> stop() => _serial(_stop);

  Future<void> _stop({String? error}) async {
    if (_process == null) {
      await _exitCleanup;
      await _stderrDrained;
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
          final result = await _request({'method': 'stop'});
          if (result['state'] != 'disconnected') {
            throw StateError('Windows core did not stop.');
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

  Future<int> measureDelay() => _serial(() async {
    final result = await _request({'method': 'delay'});
    final delay = result['delay'];
    if (delay is! int) throw StateError('Invalid delay from Windows core.');
    return delay;
  });

  Future<Map<String, dynamic>> myIp(String url) => _serial(() async {
    final result = await _request({'method': 'myip', 'url': url});
    final geo = result['geo'];
    if (geo is! Map) throw StateError('Invalid IP result from Windows core.');
    return Map<String, dynamic>.from(geo);
  });

  Future<String> sshHostKey() => _serial(() async {
    final result = await _request({'method': 'sshHostKey'});
    final key = result['hostKey'];
    if (key == null) return '';
    if (key is! String) {
      throw StateError('Invalid SSH host key from Windows core.');
    }
    return key;
  });

  Future<({int up, int down, int totalUp, int totalDown})> traffic() =>
      _serial(() async {
        final result = await _request({'method': 'traffic'});
        final sample = result['traffic'];
        if (sample is! Map ||
            sample['proxyUp'] is! int ||
            sample['proxyDown'] is! int) {
          throw StateError('Invalid traffic sample from Windows core.');
        }
        final up = sample['proxyUp'] as int;
        final down = sample['proxyDown'] as int;
        _totalUp += up;
        _totalDown += down;
        return (up: up, down: down, totalUp: _totalUp, totalDown: _totalDown);
      });

  Future<String> scannerCidrs() => _serial(() async {
    final temporary = _process == null;
    if (temporary) await _launch(proxyOnly: true);
    try {
      final response = await _request({
        'method': 'scannerCidrs',
        'assetDir': _directory,
      });
      final cidrs = response['cidrs'];
      if (cidrs is! String || cidrs.isEmpty) {
        throw StateError('Windows scanner returned no Cloudflare CIDRs.');
      }
      return cidrs;
    } finally {
      if (temporary) await _close();
    }
  });

  Future<void> startScanner(Map<String, dynamic> options) => _serial(() async {
    if (_scanning) throw StateError('Scanner is already running.');
    if (_process != null) await _stop();
    await _launch(proxyOnly: true);
    try {
      await _request({
        'method': 'scannerStart',
        'config': options,
        'assetDir': _directory,
      });
      _scanning = true;
      unawaited(_pollScanner(_process!));
    } catch (_) {
      await _close();
      rethrow;
    }
  });

  Future<void> scannerControl(String method) => _serial(() async {
    if (!_scanning) throw StateError('Scanner is not running.');
    await _request({'method': method});
  });

  Future<void> _pollScanner(Process process) async {
    try {
      while (identical(_process, process) && _scanning) {
        final result = await _serial(() async {
          if (!identical(_process, process) || !_scanning) return null;
          return _request({'method': 'scannerPoll'});
        });
        if (result == null) return;
        final event = result['event'];
        if (event == null) continue;
        if (event is! Map || event['type'] is! String) {
          throw StateError('Invalid event from Windows scanner.');
        }
        final decoded = Map<String, dynamic>.from(event);
        final terminal = ['done', 'stopped', 'error'].contains(decoded['type']);
        if (terminal) {
          await _serial(() async {
            if (identical(_process, process)) {
              _scanning = false;
              await _close();
            }
          });
        }
        _scannerEvents.add(decoded);
        if (terminal) return;
      }
    } catch (error, stack) {
      _scannerEvents.addError(error, stack);
      await _serial(() async {
        if (identical(_process, process)) {
          _scanning = false;
          await _close();
        }
      });
    }
  }

  Future<Map<String, dynamic>> _request(Map<String, Object?> request) async {
    final process = _process;
    if (process == null) throw StateError('Windows core is not running.');
    final pending = Completer<Map<String, dynamic>>();
    _pending = pending;
    try {
      process.stdin.writeln(jsonEncode(request));
      await process.stdin.flush();
    } catch (_) {
      if (identical(_pending, pending)) _pending = null;
      rethrow;
    }
    final response = await pending.future;
    final error = response['error'];
    if (error is String && error.isNotEmpty) throw StateError(error);
    return response;
  }

  void _onResponse(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map || _pending == null) {
        throw const FormatException('Unexpected Windows core response.');
      }
      final pending = _pending!;
      _pending = null;
      pending.complete(Map<String, dynamic>.from(decoded));
    } catch (error, stack) {
      _onOutputError(error, stack);
    }
  }

  void _onOutputError(Object error, StackTrace stack) {
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        StateError('Windows core output error: $error'),
        stack,
      );
    }
    _process?.kill();
  }

  void _onExit(Process process, int code) {
    if (!identical(_process, process)) return;
    _process = null;
    final message = _stderr.trim().isEmpty
        ? 'Windows core exited (code $code).'
        : _stderr.trim();
    final pending = _pending;
    _pending = null;
    final exit = _exit;
    _exit = null;
    _connectedAt = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError(message));
    }
    if (exit != null && !_closing) {
      _exitCleanup = _finishUnexpectedExit(exit, message);
      unawaited(_exitCleanup);
      return;
    }
    if (_scanning && !_closing) {
      _scannerEvents.addError(StateError(message));
      _scanning = false;
    } else if (!_closing && (exit != null || pending == null)) {
      _events.add({'state': 'disconnected', 'error': message});
    }
  }

  Future<void> _finishUnexpectedExit(WindowsExit exit, String message) async {
    try {
      await exit.stop();
      await _stderrDrained;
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
    final process = _process;
    if (process == null) {
      await _stderrDrained;
      await _logs.flush();
      return;
    }
    _closing = true;
    await process.stdin.close();
    try {
      await process.exitCode.timeout(const Duration(seconds: 10));
    } on TimeoutException {
      process.kill();
      await process.exitCode;
      throw StateError('Windows core did not stop in time.');
    } finally {
      if (identical(_process, process)) _process = null;
      _closing = false;
      await _stderrDrained;
      await _logs.flush();
    }
  }
}
