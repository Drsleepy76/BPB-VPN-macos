import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A long-lived bpb-core.exe for the work that doesn't need a connection: DNS server checks,
/// the local ECH gateway and the Xray version. It exits when the app does (its stdin closes).
class WindowsUtility {
  WindowsUtility._();

  static final instance = WindowsUtility._();

  Process? _process;
  Completer<Map<String, dynamic>>? _pending;
  Future<void> _queue = Future.value();
  bool _gateway = false;

  Future<Map<String, dynamic>> _request(Map<String, Object?> request) {
    final result = Completer<Map<String, dynamic>>();
    _queue = _queue.then((_) async {
      try {
        result.complete(await _send(request));
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  Future<Process> _ensure() async {
    final existing = _process;
    if (existing != null) return existing;
    final directory = File(Platform.resolvedExecutable).parent.path;
    final executable = '$directory${Platform.pathSeparator}bpb-core.exe';
    if (!await File(executable).exists()) {
      throw StateError('Windows core is missing: $executable');
    }
    final process = await Process.start(
      executable,
      const [],
      workingDirectory: directory,
    );
    _process = process;
    process.stderr.drain<void>();
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final pending = _pending;
          _pending = null;
          if (pending == null || pending.isCompleted) return;
          try {
            pending.complete(
              Map<String, dynamic>.from(jsonDecode(line) as Map),
            );
          } catch (error) {
            pending.completeError(StateError('Invalid core response: $error'));
          }
        });
    unawaited(
      process.exitCode.then((_) {
        if (identical(_process, process)) {
          _process = null;
          _gateway = false;
        }
        final pending = _pending;
        _pending = null;
        if (pending != null && !pending.isCompleted) {
          pending.completeError(StateError('Windows core stopped.'));
        }
      }),
    );
    return process;
  }

  Future<Map<String, dynamic>> _send(Map<String, Object?> request) async {
    final process = await _ensure();
    final pending = Completer<Map<String, dynamic>>();
    _pending = pending;
    process.stdin.writeln(jsonEncode(request));
    await process.stdin.flush();
    final response = await pending.future;
    final error = response['error'];
    if (error is String && error.isNotEmpty) throw StateError(error);
    return response;
  }

  /// The JSON result of Go's DNS server check for [request].
  Future<String> checkDns(Map<String, dynamic> request) async {
    final response = await _request({'method': 'checkDns', 'config': request});
    return '${response['text'] ?? ''}';
  }

  Future<void> startEchGateway() async {
    if (_gateway) return;
    await _request({'method': 'echGateway'});
    _gateway = true;
  }

  Future<String> xrayVersion() async =>
      '${(await _request({'method': 'version'}))['text'] ?? ''}';

  Future<Map<String, String>> versions() async {
    final response = await _request({'method': 'versions'});
    final raw = response['versions'];
    if (raw is! Map) {
      throw StateError('Invalid Windows core versions response.');
    }
    return {
      for (final entry in raw.entries)
        if (entry.value is String) '${entry.key}': entry.value as String,
    };
  }
}
