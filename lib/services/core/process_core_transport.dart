import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'core_transport.dart';

typedef CoreProcessStarter = Future<Process> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
});

class _Pending {
  final String method;
  final Completer<Map<String, dynamic>> completer = Completer();

  _Pending(this.method);
}

/// Desktop [CoreTransport] that spawns a `core/cmd/bpb-core` executable (e.g.
/// `bpb-core.exe` on Windows or `bpb-core` on Linux) and communicates over
/// `stdin` / `stdout` using line-delimited JSON.
///
/// The owner starts the process with [ensureStarted] and sends requests
/// afterwards. A transport never restarts the core by itself: after the process
/// exits, or after [close], every [send] fails, so a fresh (uninitialized) core
/// can't answer by accident. Create a new transport for a new core.
///
/// Multiple requests may be in flight concurrently; responses are matched by
/// their echoed `id`.
class ProcessCoreTransport implements CoreTransport {
  final String executablePath;
  final List<String> arguments;
  final String? workingDirectory;
  final CoreProcessStarter _startProcess;
  final void Function(String chunk)? onStderr;
  final void Function(int exitCode)? onExit;

  Process? _process;
  Future<Process>? _starting;
  Future<void> _writeQueue = Future.value();
  final Map<int, _Pending> _pending = {};
  int _nextId = 1;
  bool _closed = false;

  StreamSubscription<String>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;

  ProcessCoreTransport({
    required this.executablePath,
    this.arguments = const [],
    this.workingDirectory,
    CoreProcessStarter? startProcess,
    this.onStderr,
    this.onExit,
  }) : _startProcess =
           startProcess ??
           ((executable, args, {workingDirectory}) => Process.start(
             executable,
             args,
             workingDirectory: workingDirectory,
           ));

  bool get isRunning => _process != null;

  /// Starts the core process, or returns the running one. Safe to call
  /// concurrently; throws after [close].
  Future<Process> ensureStarted() {
    if (_closed) {
      return Future.error(const CoreException('Core transport closed.'));
    }
    final existing = _process;
    if (existing != null) return Future.value(existing);
    final inFlight = _starting;
    if (inFlight != null) return inFlight;

    final future = _launch();
    _starting = future;
    return future.whenComplete(() {
      if (identical(_starting, future)) _starting = null;
    });
  }

  Future<Process> _launch() async {
    final process = await _startProcess(
      executablePath,
      arguments,
      workingDirectory: workingDirectory,
    );
    if (_closed) {
      process.kill();
      throw const CoreException('Core transport closed.');
    }
    _process = process;

    _stderrSub = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (chunk) => onStderr?.call(chunk),
          onError: (_) {},
          cancelOnError: true,
        );

    _stdoutSub = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(
          _onLine,
          onError: (Object error, StackTrace _) {
            _failAllPending('Core stdout error: $error');
          },
          onDone: () {
            if (identical(_process, process)) {
              _failAllPending('Core output stream closed unexpectedly.');
            }
          },
        );

    unawaited(process.exitCode.then((code) => _onProcessExit(process, code)));
    return process;
  }

  @override
  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
  ]) async {
    final process = _process;
    if (process == null) {
      throw CoreException(
        _closed ? 'Core transport closed.' : 'Core process is not running.',
        method: method,
      );
    }
    final id = _nextId++;
    final pending = _Pending(method);
    _pending[id] = pending;

    final line = encodeCoreRequest(id, method, params);
    unawaited(
      _enqueueWrite(process, line).catchError((Object error, StackTrace stack) {
        final failed = _pending.remove(id);
        if (failed != null && !failed.completer.isCompleted) {
          failed.completer.completeError(
            error is CoreException
                ? error
                : CoreException(
                    'Failed to write request: $error',
                    method: method,
                  ),
            stack,
          );
        }
      }),
    );

    return pending.completer.future;
  }

  Future<void> _enqueueWrite(Process process, String line) {
    final completer = Completer<void>();
    _writeQueue = _writeQueue.then((_) async {
      try {
        if (!identical(_process, process) || _closed) {
          throw const CoreException('Core process is not running.');
        }
        process.stdin.writeln(line);
        await process.stdin.flush();
        completer.complete();
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  void _onLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;

    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;

    final rawId = decoded['id'];
    if (rawId is! int) return;

    final pending = _pending.remove(rawId);
    if (pending == null || pending.completer.isCompleted) return;

    try {
      pending.completer.complete(
        decodeCoreResponse(trimmed, method: pending.method),
      );
    } catch (error, stack) {
      pending.completer.completeError(error, stack);
    }
  }

  void _onProcessExit(Process process, int code) {
    // close() detaches the process first, so this is only a crash or an exit
    // the core chose on its own.
    if (!identical(_process, process)) return;
    _process = null;
    _failAllPending('Core process exited unexpectedly (code $code).');
    onExit?.call(code);
  }

  void _failAllPending(String message) {
    if (_pending.isEmpty) return;
    final entries = _pending.values.toList();
    _pending.clear();
    for (final entry in entries) {
      if (!entry.completer.isCompleted) {
        entry.completer.completeError(
          CoreException(message, method: entry.method),
        );
      }
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    final process = _process;
    _process = null;
    _failAllPending('Core transport closed.');

    if (process != null) {
      try {
        await process.stdin.close();
      } catch (_) {}
      try {
        await process.exitCode.timeout(const Duration(seconds: 3));
      } catch (_) {
        process.kill();
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
    }

    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
  }
}
