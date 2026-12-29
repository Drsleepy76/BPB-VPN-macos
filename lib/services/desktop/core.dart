import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/controlled_launch.dart';
import '../core/core.dart';
import '../log_chunk.dart';
import 'logs.dart';

/// The desktop (Windows / macOS) core process: bpb-core next to the app executable, driven
/// over its JSON API. The platform differences are the executable name, the data root for
/// logs, and Windows' wintun.dll, which TUN mode loads at run time; macOS TUN mode (utun)
/// is not wired up yet, so macOS runs proxy modes only for now.
class DesktopCore {
  DesktopCore._(
    this._directory,
    this._startProcess,
    String? dataRoot, {
    required this.platformLabel,
    required this.executableName,
    required this.tunFile,
  }) : _logs = DesktopLogs(dataRoot),
       _experimentalProcessBypass = const bool.fromEnvironment(
         'BPB_WINDOWS_EXPERIMENTAL_PROCESS_BYPASS',
         defaultValue: true,
       );

  @visibleForTesting
  DesktopCore.forTesting(
    String directory,
    this._startProcess, {
    String? dataRoot,
    bool? experimentalProcessBypass,
    this.platformLabel = 'Windows',
    this.executableName = 'bpb-core.exe',
    this.tunFile = 'wintun.dll',
  }) : _directory = directory,
       _logs = DesktopLogs(dataRoot ?? directory),
       _experimentalProcessBypass = experimentalProcessBypass ?? false;

  static final instance = DesktopCore._(
    File(Platform.resolvedExecutable).parent.path,
    (executable, arguments, {workingDirectory}) => Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
    ),
    Platform.isWindows ? Platform.environment['LOCALAPPDATA'] : _macDataRoot(),
    platformLabel: Platform.isWindows ? 'Windows' : 'macOS',
    executableName: Platform.isWindows ? 'bpb-core.exe' : 'bpb-core',
    tunFile: Platform.isWindows ? 'wintun.dll' : null,
  );

  /// ~/Library/Application Support, where the logs' `BPB VPN` folder goes.
  static String? _macDataRoot() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    return '$home${Platform.pathSeparator}Library'
        '${Platform.pathSeparator}Application Support';
  }

  /// "Windows" or "macOS", for error messages.
  final String platformLabel;

  /// The core binary's file name next to the app executable.
  final String executableName;

  /// A file TUN mode needs next to the core (Windows: wintun.dll); null where TUN
  /// needs no bundled driver.
  final String? tunFile;

  final String _directory;
  final CoreProcessStarter _startProcess;
  final DesktopLogs _logs;
  final bool _experimentalProcessBypass;
  final _events = StreamController<Map<String, Object?>>.broadcast();
  Stream<Map<String, Object?>> get events => _events.stream;
  final _scannerEvents = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get scannerEvents => _scannerEvents.stream;

  ProcessCoreTransport? _transport;
  CoreClient? _client;
  int _generation = 0;
  Future<void> _queue = Future.value();

  /// How often [stop] was called. A start that finds it changed knows the user stopped it, and
  /// does not connect.
  int _stopRequests = 0;

  /// Starts called and not finished yet: for them [stop] has something to cancel even before
  /// the core process exists.
  int _startsPending = 0;
  String _stderr = '';
  int _totalUp = 0;
  int _totalDown = 0;
  bool _scanning = false;
  _VpnLoop? _loop;

  String _file(String name) => '$_directory${Platform.pathSeparator}$name';

  String get _executable => _file(executableName);

  CoreClient _requireClient() {
    final client = _client;
    if (client == null) throw StateError('$platformLabel core is not running.');
    return client;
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
    Map<String, dynamic>? sniSpoof,
    ControlledLaunch? controlled,
  }) {
    final stopsBefore = _stopRequests;
    _startsPending++;
    return _serial(
      () => _connect(
        config,
        proxyOnly: proxyOnly,
        verify: verify,
        sshConfig: sshConfig,
        sniSpoof: sniSpoof,
        controlled: controlled,
        stopsBefore: stopsBefore,
      ),
    ).whenComplete(() => _startsPending--);
  }

  Future<void> _connect(
    Map<String, dynamic> config, {
    required bool proxyOnly,
    required bool verify,
    String? sshConfig,
    Map<String, dynamic>? sniSpoof,
    ControlledLaunch? controlled,
    required int stopsBefore,
  }) async {
    bool cancelled() => _stopRequests != stopsBefore;
    if (cancelled()) {
      // Stopped before this start ran. With a core process around, the queued stop ends it and
      // reports; without one nothing else will.
      if (_transport == null) _events.add({'state': 'disconnected'});
      return;
    }
    if (_scanning) {
      throw StateError('Stop the scanner before connecting.');
    }
    if (controlled != null &&
        controlled.name != 'tor' &&
        controlled.name != 'psiphon') {
      throw StateError('Unknown controlled core: ${controlled.name}');
    }
    if (controlled != null &&
        controlled.direct &&
        !proxyOnly &&
        !_experimentalProcessBypass) {
      throw UnsupportedError(
        'Direct Tor and Psiphon VPN connections are not yet available on $platformLabel. Use proxy mode.',
      );
    }

    Map<String, dynamic>? ssh;
    if (sshConfig != null && sshConfig.isNotEmpty) {
      final decoded = jsonDecode(sshConfig);
      if (decoded is! Map) {
        throw StateError('Invalid SSH configuration.');
      }
      ssh = Map<String, dynamic>.from(decoded);
      if (ssh.isEmpty) ssh = null;
    }
    final exit = controlled == null
        ? null
        : (Map<String, dynamic>.of(controlled.toJson())..remove('name'));

    var reuse =
        _transport != null &&
        _client != null &&
        (proxyOnly || tunFile == null || await File(_file(tunFile!)).exists());
    if (reuse && _loop != null) {
      _loop!.superseded = true;
      _events.add({'state': 'connecting', 'detail': 'Reconnecting…'});
      try {
        await _endConnection();
      } catch (_) {
        await _close();
        reuse = false;
      }
    }
    if (reuse) {
      _stderr = '';
      _totalUp = _totalDown = 0;
    } else {
      if (_transport != null) await _stop();
      _events.add({'state': 'connecting'});
      await _launch(proxyOnly: proxyOnly);
    }

    // Stopped while the core was starting: do not connect. The stop that is queued next closes
    // the core and reports disconnected.
    if (cancelled()) return;

    final gen = _generation;
    final client = _requireClient();
    try {
      await client.startVpn(
        config: config,
        verify: verify,
        ssh: ssh,
        sniSpoof: sniSpoof,
        psiphon: controlled?.name == 'psiphon' ? exit : null,
        tor: controlled?.name == 'tor' ? exit : null,
      );
    } catch (error) {
      if (reuse) {
        _events.add({'state': 'disconnected', 'error': '$error'});
      } else {
        await _close();
      }
      rethrow;
    }

    final loop = _VpnLoop(gen);
    _loop = loop;
    loop.done = _pollVpn(loop, client);
    unawaited(
      loop.done.then(
        (_) => _serial(() async {
          if (identical(_loop, loop) && loop.ended) await _close();
        }),
      ),
    );
  }

  Future<LogChunk> readLog(String name, {int offset = 0, String head = ''}) =>
      _logs.readFrom(name, offset: offset, head: head);

  Future<Map<String, int>> logSizes() => _logs.sizes();

  Future<void> clearLog() => _logs.clear();

  Future<void> _launch({required bool proxyOnly}) async {
    if (!await File(_executable).exists()) {
      throw StateError('$platformLabel core is missing: $_executable');
    }
    for (final name in [
      'geoip.dat',
      'geosite.dat',
      if (!proxyOnly && tunFile != null) tunFile!,
    ]) {
      if (!await File(_file(name)).exists()) {
        throw StateError('$platformLabel core file is missing: $name');
      }
    }
    _stderr = '';
    _totalUp = _totalDown = 0;
    final gen = ++_generation;

    final transport = ProcessCoreTransport(
      executablePath: _executable,
      workingDirectory: _directory,
      startProcess: _startProcess,
      onStderr: (text) {
        if (_generation != gen) return;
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
      await client.init(_directory, logDir: _logs.directoryPath);
    } catch (_) {
      await _close();
      rethrow;
    }
  }

  Future<void> _pollVpn(_VpnLoop loop, CoreClient client) async {
    try {
      while (_generation == loop.generation) {
        final events = await client.pollVpn(timeoutMs: 1000);
        for (final event in events) {
          final state = event['state'];
          // After a stop was asked for, only the way down is shown: a late "connecting" or
          // "connected" (a check that was running) must not bring the button back.
          final late =
              loop.stopRequested &&
              state != 'disconnecting' &&
              state != 'disconnected';
          if (!loop.superseded && !late) {
            _events.add(Map<String, Object?>.from(event));
          }
          if (state == 'disconnected') {
            loop.ended = true;
            return;
          }
        }
      }
    } catch (_) {
      // The unexpected-exit handler reports a core process failure.
      return;
    }
  }

  Future<void> _endConnection() async {
    final loop = _loop;
    if (loop == null) return;
    await _requireClient().stopVpn();
    await loop.done.timeout(const Duration(seconds: 5), onTimeout: () {});
    _loop = null;
  }

  /// Stops the connection. The app shows "disconnecting" at once, before the stop itself runs
  /// (it waits for the start in progress, if any), as on Android.
  Future<void> stop() {
    _stopRequests++;
    final loop = _loop;
    if (loop != null && !loop.ended) {
      loop.stopRequested = true;
      _events.add({'state': 'disconnecting'});
    } else if (_startsPending > 0) {
      _events.add({'state': 'disconnecting'});
    }
    return _serial(_stop);
  }

  Future<void> _stop() async {
    if (_transport == null) return;
    final loop = _loop;
    try {
      await _endConnection();
    } catch (failure) {
      await _close();
      _events.add({'state': 'disconnected', 'error': '$failure'});
      rethrow;
    }
    if (loop == null || !loop.ended) {
      _events.add({'state': 'disconnected'});
    }
    await _close();
  }

  // The requests below do not change the core's state, and the core answers requests
  // concurrently, so they do not wait in the queue of start and stop: a slow exit-IP lookup must
  // never hold up a disconnect.

  Future<int> measureDelay() => _requireClient().measureDelay();

  Future<Map<String, dynamic>> myIp(String url) async {
    final res = await _requireClient().myIp(url);
    return res.toJson();
  }

  Future<String> sshHostKey() => _requireClient().sshHostKey();

  Future<({int up, int down, int totalUp, int totalDown})> traffic() async {
    final sample = await _requireClient().traffic();
    _totalUp += sample.proxyUp;
    _totalDown += sample.proxyDown;
    return (
      up: sample.proxyUp,
      down: sample.proxyDown,
      totalUp: _totalUp,
      totalDown: _totalDown,
    );
  }

  Future<String> scannerCidrs() => _serial(() async {
    final temporary = _transport == null;
    if (temporary) await _launch(proxyOnly: true);
    try {
      final cidrs = await _requireClient().geoCidrs('cloudflare');
      if (cidrs.isEmpty) {
        throw StateError(
          '$platformLabel scanner returned no Cloudflare CIDRs.',
        );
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
          throw StateError('Invalid event from $platformLabel scanner.');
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
    _loop = null;
    final message = _stderr.trim().isEmpty
        ? '$platformLabel core exited (code $code).'
        : _stderr.trim();
    if (_scanning) {
      _scannerEvents.addError(StateError(message));
      _scanning = false;
    } else {
      _events.add({'state': 'disconnected', 'error': message});
    }
  }

  Future<void> _close() async {
    _generation++;
    final transport = _transport;
    _transport = null;
    _client = null;
    _loop = null;
    if (transport != null) {
      await transport.close();
    }
  }
}

class _VpnLoop {
  _VpnLoop(this.generation);

  final int generation;
  bool superseded = false;

  /// [DesktopCore.stop] was called: later connecting / connected events are dropped.
  bool stopRequested = false;
  bool ended = false;
  Future<void> done = Future.value();
}
