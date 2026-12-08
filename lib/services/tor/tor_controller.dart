import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'tor_config.dart';
import 'tor_install.dart';

typedef StartTorProcess = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
});

/// Runs Tor and follows it through the control port: bootstrap progress (ready at 100%) and
/// circuits lost / established once connected. The same for every use of Tor on Windows and
/// for the setup wizard on every platform. Tor's output is only logged, and checked for
/// errors; readiness never comes from it.
class TorController {
  TorController._(this._process, this._controlPort, this._cookie, this._onLog, this._onDetail) {
    _ready.future.ignore();
    final stdoutDone = Completer<void>();
    final stderrDone = Completer<void>();
    _streamsDrained = Future.wait([stdoutDone.future, stderrDone.future]);
    _process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_line, onError: _outputError, onDone: stdoutDone.complete);
    _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_line, onError: _outputError, onDone: stderrDone.complete);
    unawaited(
      _process.exitCode.then(
        (code) {
          _running = false;
          if (!_stopping) _error ??= 'tor stopped (code $code).';
          if (!_ready.isCompleted) {
            _ready.completeError(StateError(_stopping ? 'tor stopped.' : _error!));
          }
          _done.complete(_stopping ? null : _error);
        },
        onError: (Object error, StackTrace stack) {
          _running = false;
          if (!_ready.isCompleted) _ready.completeError(error, stack);
          _done.complete('tor process error: $error');
        },
      ),
    );
    unawaited(_follow());
  }

  final Process _process;
  final int _controlPort;
  final File _cookie;
  final void Function(String)? _onLog;
  final void Function(String?)? _onDetail;
  late final Future<List<void>> _streamsDrained;
  final _ready = Completer<void>();
  final _done = Completer<String?>();
  Socket? _socket;
  bool _running = true;
  bool _stopping = false;
  bool _connected = false;
  int _progress = 0;
  String? _error;

  /// Completes at 100%; fails if Tor stops first, or its bridge transport can't start.
  Future<void> get ready => _ready.future;

  /// When Tor ends: why, or null if [stop] ended it.
  Future<String?> get done => _done.future;

  /// Bootstrap progress, 0-100.
  int get progress => _progress;
  bool get running => _running;
  bool get exited => !_running;

  /// Why Tor stopped by itself, if it did.
  String? get error => _error;

  /// The setup wizard's Tor ("Retry with Tor"): started from the app (no VPN, no Xray) with
  /// [bridges] (all in one torrc: Tor uses whichever connects), it serves an HTTP CONNECT
  /// proxy on [torHttpPort].
  static Future<TorController> startSetup(List<String> bridges) async {
    if (bridges.isEmpty) throw StateError('No bridges');
    final install = await TorInstall.locate();
    final sep = Platform.pathSeparator;
    final directory = '${install.dataRoot}${sep}tor-setup';
    return start(
      install: install,
      directory: directory,
      workingDirectory: install.workingDirectory,
      config: TorConfig(
        dataDirectory: '$directory${sep}data',
        ownerPid: pid,
        httpTunnelPort: torHttpPort,
        controlPort: torControlPort,
        bridges: bridges,
        lyrebird: install.lyrebird,
      ),
    );
  }

  /// Writes [config] as the torrc in [directory] and starts Tor. [config] must open the
  /// control port. [onDetail] gets what Tor is doing ("Tor · Bootstrapped 45%"), null when
  /// it is connected and well.
  static Future<TorController> start({
    required TorInstall install,
    required TorConfig config,
    required String directory,
    String? workingDirectory,
    StartTorProcess startProcess = _startProcess,
    void Function(String line)? onLog,
    void Function(String? detail)? onDetail,
  }) async {
    final controlPort = config.controlPort;
    if (controlPort == null) throw StateError('Tor needs its control port.');
    if (!await File(install.executable).exists()) {
      throw StateError('Tor executable is missing: ${install.executable}');
    }
    final sep = Platform.pathSeparator;
    await Directory(directory).create(recursive: true);
    final torrc = File('$directory${sep}torrc');
    await torrc.writeAsString(config.toTorrc(), flush: true);
    // A cookie from the last run would be stale; Tor writes a new one when it starts.
    final cookie = File('${config.dataDirectory}${sep}control_auth_cookie');
    if (await cookie.exists()) await cookie.delete();
    final process = await startProcess(
      install.executable,
      ['-f', torrc.path],
      workingDirectory: workingDirectory ?? directory,
    );
    return TorController._(process, controlPort, cookie, onLog, onDetail);
  }

  static Future<Process> _startProcess(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) => Process.start(executable, arguments, workingDirectory: workingDirectory);

  void _line(String line) {
    _onLog?.call('$line\n');
    if (line.contains('[err]')) {
      final i = line.indexOf('] ');
      _error = i < 0 ? line : line.substring(i + 2);
    }
    if (line.contains('Managed proxy at ') && line.contains('failed at launch.')) {
      _fail('Tor bridge transport failed to start. See the Tor log.');
    }
  }

  void _outputError(Object error, StackTrace stack) {
    _fail('tor output error: $error', stack);
    _process.kill();
  }

  void _fail(String message, [StackTrace? stack]) {
    _error = message;
    if (!_ready.isCompleted) _ready.completeError(StateError(message), stack);
  }

  void _markReady() {
    if (_ready.isCompleted) return;
    _connected = true;
    _onDetail?.call(null);
    _ready.complete();
  }

  /// Follows Tor through its control port until it stops.
  Future<void> _follow() async {
    try {
      while (_running && _socket == null) {
        if (await _cookie.exists() && await _cookie.length() == 32) {
          try {
            _socket = await Socket.connect(
              '127.0.0.1',
              _controlPort,
              timeout: const Duration(seconds: 1),
            );
          } on IOException {
            // Not listening yet.
          }
        }
        if (_socket == null) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      final socket = _socket;
      if (socket == null || _stopping) return;
      final lines = StreamIterator(
        socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      Future<bool> ok() async =>
          await lines.moveNext() && lines.current.startsWith('250');
      final cookie = (await _cookie.readAsBytes())
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      socket.write('AUTHENTICATE $cookie\r\n');
      if (!await ok()) return _fail('Tor control port login failed.');
      socket.write('SETEVENTS STATUS_CLIENT\r\n');
      if (!await ok()) return _fail('Tor control port events failed.');
      // The phase reached before we subscribed; events follow from here.
      socket.write('GETINFO status/bootstrap-phase\r\n');
      var lost = false;
      while (_running && await lines.moveNext()) {
        final line = lines.current;
        if (line.contains(' BOOTSTRAP ')) {
          // "650 STATUS_CLIENT NOTICE BOOTSTRAP PROGRESS=45 TAG=… SUMMARY="…"", or the same
          // after "250-status/bootstrap-phase=".
          final value = int.tryParse(
            RegExp(r'PROGRESS=(\d+)').firstMatch(line)?.group(1) ?? '',
          );
          if (value == null) continue;
          if (value > _progress) _progress = value;
          if (_progress >= 100) {
            _markReady();
          } else if (!_connected) {
            _onDetail?.call('Tor · Bootstrapped $_progress%');
          }
        } else if (line.contains('CIRCUIT_NOT_ESTABLISHED')) {
          if (_connected && !lost) {
            lost = true;
            final reason = RegExp(r'REASON=(\S+)').firstMatch(line)?.group(1);
            _onLog?.call('[App] Tor circuits lost${reason == null ? '' : ' ($reason)'}\n');
            _onDetail?.call('Tor · Reconnecting…');
          }
        } else if (line.contains('CIRCUIT_ESTABLISHED')) {
          if (lost) {
            lost = false;
            _onLog?.call('[App] Tor circuits established\n');
            _onDetail?.call(null);
          }
        }
      }
    } on IOException {
      // Tor exited or was stopped.
    } finally {
      _socket?.destroy();
    }
  }

  Future<void> stop() async {
    if (_stopping) {
      await done;
      await _streamsDrained;
      return;
    }
    _stopping = true;
    _socket?.destroy();
    if (_running) {
      _process.kill();
      try {
        await _process.exitCode.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        if (!_process.kill(ProcessSignal.sigkill)) {
          throw StateError('Could not stop Tor.');
        }
        await _process.exitCode.timeout(const Duration(seconds: 5));
      }
    }
    await done;
    await _streamsDrained;
  }
}
