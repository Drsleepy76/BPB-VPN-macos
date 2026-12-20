import 'dart:async';
import 'dart:io';

import '../core/core.dart';

/// A long-lived bpb-core.exe for the work that doesn't need a connection: DNS server checks,
/// the local ECH gateway and the cores' versions. It exits when the app does (its stdin closes).
class WindowsUtility {
  WindowsUtility._();

  static final instance = WindowsUtility._();

  CoreClient? _client;
  Future<CoreClient>? _starting;
  bool _gateway = false;

  String get _directory => File(Platform.resolvedExecutable).parent.path;

  Future<CoreClient> _ensure() {
    final existing = _client;
    if (existing != null) return Future.value(existing);
    return _starting ??= _launch().whenComplete(() => _starting = null);
  }

  Future<CoreClient> _launch() async {
    final executable = '$_directory${Platform.pathSeparator}bpb-core.exe';
    if (!await File(executable).exists()) {
      throw StateError('Windows core is missing: $executable');
    }
    final transport = ProcessCoreTransport(
      executablePath: executable,
      workingDirectory: _directory,
      onStderr: (_) {},
      onExit: (_) {
        // The next request starts a new core.
        _client = null;
        _gateway = false;
      },
    );
    await transport.ensureStarted();
    return _client = CoreClient(transport);
  }

  /// Go's DNS server check for [request]: `{ok, latency}`.
  Future<Map<String, dynamic>> checkDns(Map<String, dynamic> request) async =>
      (await _ensure()).checkDns(request);

  Future<void> startEchGateway() async {
    if (_gateway) return;
    await (await _ensure()).startEchGateway();
    _gateway = true;
  }

  /// The versions of Xray (from the core) and of the Psiphon and Tor binaries next to it, from
  /// their own reports; empty for one that can't be run.
  Future<Map<String, String>> versions() async {
    final client = await _ensure();
    final psiphon = '$_directory${Platform.pathSeparator}bpb-psiphon.exe';
    final tor = [
      _directory,
      'tor-expert',
      'tor',
      'tor.exe',
    ].join(Platform.pathSeparator);
    final reports = await Future.wait([
      client.version(),
      _binaryVersion(psiphon, '-version'),
      _binaryVersion(tor, '--version'),
    ]);
    return {'xray': reports[0], 'psiphon': reports[1], 'tor': reports[2]};
  }

  static Future<String> _binaryVersion(String path, String argument) async {
    try {
      final result = await Process.run(path, [
        argument,
      ]).timeout(const Duration(seconds: 5));
      if (result.exitCode != 0) return '';
      return '${result.stdout}${result.stderr}'.trim();
    } catch (_) {
      return '';
    }
  }
}
