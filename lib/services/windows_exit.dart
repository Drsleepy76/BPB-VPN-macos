import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'xray/builds/constants.dart';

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

class WindowsExit {
  WindowsExit._(this._process, this.name, this._onDetail, this._onLog) {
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
  final String name;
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

  Future<void> get ready => _ready.future;
  Future<String?> get done => _done.future;
  bool get exited => _exited;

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
    late final String executable;
    late final List<String> arguments;
    var workingDirectory = dir.path;
    if (options.name == 'psiphon') {
      executable = _join(assets, 'bpb-psiphon.exe');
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
      arguments = ['-config', file.path];
    } else {
      final tor = _join(assets, 'tor-expert');
      executable = _join(_join(tor, 'tor'), 'tor.exe');
      final transports = _join(_join(tor, 'tor'), 'pluggable_transports');
      final bridges = await _bridges(options, transports);
      if (bridges.isNotEmpty) workingDirectory = transports;
      final data = _join(dir.path, 'data');
      final lines = [
        'DataDirectory ${_quote(data)}',
        'SocksPort 127.0.0.1:$exitPort',
        'DNSPort 127.0.0.1:$exitDnsPort',
        'GeoIPFile ${_quote(_join(_join(tor, 'data'), 'geoip'))}',
        'GeoIPv6File ${_quote(_join(_join(tor, 'data'), 'geoip6'))}',
        'Log notice stdout',
        'ClientOnly 1',
        'AvoidDiskWrites 1',
        '__OwningControllerProcess $pid',
        if (options.region.isNotEmpty) ...[
          'ExitNodes {${options.region.toLowerCase()}}',
          'StrictNodes 1',
        ],
        if (!options.direct) 'Socks5Proxy 127.0.0.1:$exitUpstreamPort',
        if (bridges.isNotEmpty) ...[
          'UseBridges 1',
          r'ClientTransportPlugin meek_lite,obfs4,webtunnel exec .\lyrebird.exe',
          r'ClientTransportPlugin snowflake exec .\lyrebird.exe',
          for (final bridge in bridges) 'Bridge $bridge',
        ],
      ];
      final file = File(_join(dir.path, 'torrc'));
      await file.writeAsString('${lines.join('\n')}\n', flush: true);
      arguments = ['-f', file.path];
    }
    if (!await File(executable).exists()) {
      throw StateError('Windows exit executable is missing: $executable');
    }
    final process = await startProcess(
      executable,
      arguments,
      workingDirectory: workingDirectory,
    );
    return WindowsExit._(process, options.name, onDetail, onLog);
  }

  static Future<List<String>> _bridges(
    WindowsExitOptions options,
    String transports,
  ) async {
    final type = options.torBridge;
    if (!options.direct || type == null || type == 'direct') return [];
    late List<String> bridges;
    if (type == 'custom') {
      bridges = options.torCustomBridges;
    } else {
      final json = jsonDecode(
        await File(_join(transports, 'pt_config.json')).readAsString(),
      );
      final entries = json is Map ? json['bridges'] : null;
      final value = entries is Map
          ? entries[type == 'snowflake-amp' ? 'snowflake' : type]
          : null;
      if (value is! List || value.any((item) => item is! String)) {
        throw StateError('No built-in $type bridges.');
      }
      bridges = value.cast<String>();
      if (type == 'snowflake-amp') {
        bridges = bridges.map((bridge) {
          final parts = bridge.split(RegExp(r'\s+')).where((part) {
            final key = part.split('=').first;
            return !{'url', 'front', 'fronts', 'ampcache'}.contains(key);
          });
          return '${parts.join(' ')} url=https://snowflake-broker.torproject.net/ '
              'ampcache=https://cdn.ampproject.org/ front=www.google.com';
        }).toList();
      }
    }
    if (bridges.isEmpty ||
        bridges.any(
          (bridge) =>
              bridge.trim().isEmpty || bridge.contains(RegExp(r'[\r\n]')),
        )) {
      throw StateError('Invalid Tor bridges.');
    }
    return bridges;
  }

  static String _join(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';

  static String _quote(String path) =>
      '"${path.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

  void _line(String line) {
    _onLog('$line\n');
    if (name == 'tor') {
      if (line.contains('[err]')) _lastError = line;
      if (line.contains('Managed proxy at ') &&
          line.contains('failed at launch.')) {
        _lastError = 'Tor bridge transport failed to start. See the Tor log.';
        if (!_ready.isCompleted) _ready.completeError(StateError(_lastError!));
      }
      final match = RegExp(r'Bootstrapped (\d+)%').firstMatch(line);
      if (match != null) {
        final progress = int.parse(match.group(1)!);
        if (progress >= 100) {
          _markReady();
        } else if (!_connected) {
          _onDetail('Tor · Bootstrapped $progress%');
        }
      }
      return;
    }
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

  Future<void> stop() async {
    if (_stopping) {
      await done;
      await _streamsDrained;
      return;
    }
    _stopping = true;
    if (!_exited) {
      await _process.stdin.close();
      if (name == 'tor') _process.kill();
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
