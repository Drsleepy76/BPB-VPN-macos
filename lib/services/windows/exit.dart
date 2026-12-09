import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../tor/tor_controller.dart';
import '../tor/tor_install.dart';
import '../xray/builds/constants.dart';

typedef StartWindowsExitProcess = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
});

class WindowsExitOptions {
  const WindowsExitOptions({
    required this.name,
    required this.direct,
    this.region = '',
    this.torBridge,
    this.torCustomBridges = const [],
    this.psiphonConfig,
  });

  final String name;
  final bool direct;
  final String region;
  final String? torBridge;
  final List<String> torCustomBridges;
  final Map<String, dynamic>? psiphonConfig;
}

/// The exit process the Windows core runs beside Xray: Tor ([TorController]) or Psiphon.
abstract class WindowsExit {
  String get name;

  /// Completes once the exit is connected; fails if it stops first.
  Future<void> get ready;

  /// When the exit ends: why, or null if [stop] ended it.
  Future<String?> get done;
  bool get exited;
  Future<void> stop();

  static Future<WindowsExit> start({
    required WindowsExitOptions options,
    required String assets,
    required String dataRoot,
    required StartWindowsExitProcess startProcess,
    required void Function(String?) onDetail,
    required void Function(String) onLog,
  }) async {
    if (options.name != 'tor' && options.name != 'psiphon') {
      throw StateError('Unknown Windows exit: ${options.name}');
    }
    if (options.region.isNotEmpty &&
        !RegExp(r'^[A-Za-z]{2}$').hasMatch(options.region)) {
      throw StateError('Invalid exit region.');
    }
    final dir = Directory(_join(dataRoot, options.name));
    await dir.create(recursive: true);
    if (options.name == 'tor') {
      final install = TorInstall.windows(assets, dataRoot);
      final torConfig = await install.exitConfig(
        region: options.region,
        direct: options.direct,
        bridge: options.torBridge,
        customBridges: options.torCustomBridges,
        ownerPid: pid,
      );
      return _TorExit(
        await TorController.start(
          install: install,
          directory: dir.path,
          workingDirectory: torConfig.bridges.isNotEmpty
              ? install.workingDirectory
              : null,
          config: torConfig,
          startProcess: startProcess,
          onLog: onLog,
          onDetail: onDetail,
        ),
      );
    }
    final executable = _join(assets, 'bpb-psiphon.exe');
    final source = File(_join(assets, 'psiphon_config.json'));
    final json = jsonDecode(await source.readAsString());
    if (json is! Map) throw StateError('Invalid Psiphon configuration.');
    final config = <String, dynamic>{
      ...Map<String, dynamic>.from(json),
      ...?options.psiphonConfig,
      'ClientPlatform': 'Windows_BPB',
      'DataRootDirectory': dir.path,
      'EgressRegion': options.region,
      if (!options.direct)
        'UpstreamProxyURL': 'socks5://127.0.0.1:$exitUpstreamPort',
      'BpbSocksListen': '127.0.0.1:$exitPort',
      'BpbDnsListen': '127.0.0.1:$exitDnsPort',
    };
    if (options.direct) config.remove('UpstreamProxyURL');
    final file = File(_join(dir.path, 'config.json'));
    await file.writeAsString(jsonEncode(config), flush: true);
    if (!await File(executable).exists()) {
      throw StateError('Windows exit executable is missing: $executable');
    }
    final process = await startProcess(
      executable,
      ['-config', file.path],
      workingDirectory: dir.path,
    );
    return _PsiphonExit(process, onDetail, onLog);
  }

  static String _join(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';
}

class _TorExit implements WindowsExit {
  _TorExit(this._tor);

  final TorController _tor;

  @override
  String get name => 'tor';
  @override
  Future<void> get ready => _tor.ready;
  @override
  Future<String?> get done => _tor.done;
  @override
  bool get exited => _tor.exited;
  @override
  Future<void> stop() => _tor.stop();
}

class _PsiphonExit implements WindowsExit {
  _PsiphonExit(this._process, this._onDetail, this._onLog) {
    _ready.future.ignore();
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    _streamsDrained = Future.wait([stdoutDone.future, stderrDone.future]);
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_line, onError: _outputError, onDone: stdoutDone.complete);
    _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_line, onError: _outputError, onDone: stderrDone.complete);
    unawaited(
      _process.exitCode.then(
        (code) {
          _exited = true;
          final error = _lastError ?? '$name stopped (code $code).';
          if (!_ready.isCompleted) {
            _ready.completeError(
              StateError(_stopping ? '$name stopped.' : error),
            );
          }
          _done.complete(_stopping ? null : error);
        },
        onError: (Object error, StackTrace stack) {
          _exited = true;
          if (!_ready.isCompleted) _ready.completeError(error, stack);
          _done.complete('$name process error: $error');
        },
      ),
    );
  }

  final Process _process;
  final void Function(String?) _onDetail;
  final void Function(String) _onLog;
  late final Future<List<void>> _streamsDrained;
  final _ready = Completer<void>();
  final _done = Completer<String?>();
  bool _stopping = false;
  bool _exited = false;
  bool _connected = false;
  int _failedAttempts = 0;
  String? _lastError;

  @override
  String get name => 'psiphon';
  @override
  Future<void> get ready => _ready.future;
  @override
  Future<String?> get done => _done.future;
  @override
  bool get exited => _exited;

  void _line(String line) {
    _onLog('$line\n');
    if (!line.startsWith('{')) return;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    if (decoded['event'] == 'error') {
      _lastError = '${decoded['message'] ?? 'Psiphon error'}';
      if (!_ready.isCompleted) _ready.completeError(StateError(_lastError!));
    } else if (decoded['event'] == 'ready') {
      _markReady();
    } else if (decoded['noticeType'] == 'Info' && !_connected) {
      final data = decoded['data'];
      final message = data is Map ? data['message'] : null;
      if (message is String && message.startsWith('failed to connect to ')) {
        _failedAttempts++;
        _onDetail(
          'Psiphon · $_failedAttempts server${_failedAttempts == 1 ? '' : 's'} failed',
        );
      }
    } else if (decoded['noticeType'] == 'Tunnels' && _connected) {
      final data = decoded['data'];
      if (data is Map && data['count'] is num) {
        _onDetail(
          (data['count'] as num) > 0 ? null : 'Psiphon · Reconnecting…',
        );
      }
    }
  }

  void _markReady() {
    if (_ready.isCompleted) return;
    _connected = true;
    _onDetail(null);
    _ready.complete();
  }

  void _outputError(Object error, StackTrace stack) {
    _lastError = '$name output error: $error';
    if (!_ready.isCompleted) {
      _ready.completeError(StateError(_lastError!), stack);
    }
    _process.kill();
  }

  @override
  Future<void> stop() async {
    if (_stopping) {
      await done;
      await _streamsDrained;
      return;
    }
    _stopping = true;
    if (!_exited) {
      await _process.stdin.close();
      try {
        await _process.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        if (!_process.kill()) throw StateError('Could not stop $name.');
        await _process.exitCode.timeout(const Duration(seconds: 5));
      }
    }
    await done;
    await _streamsDrained;
  }
}
