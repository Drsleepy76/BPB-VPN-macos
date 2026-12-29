import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/desktop/core.dart';
import 'package:bpb/services/macos/platform.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('networksetup proxy output parses enabled, server and port', () {
    expect(
      MacosPlatform.parseNetworkSetupProxy(
        'Enabled: Yes\nServer: 127.0.0.1\nPort: 10808\n'
        'Authenticated Proxy Enabled: 0\n',
      ),
      {'enabled': true, 'server': '127.0.0.1', 'port': 10808},
    );
    expect(
      MacosPlatform.parseNetworkSetupProxy(
        'Enabled: No\nServer:\nPort: 0\nAuthenticated Proxy Enabled: 0\n',
      ),
      {'enabled': false, 'server': '', 'port': 0},
    );
  });

  test('network services drop the header and disabled services', () {
    expect(
      MacosPlatform.parseNetworkServices(
        'An asterisk (*) denotes that a network service is disabled.\n'
        'Wi-Fi\n*Bluetooth PAN\nThunderbolt Bridge\n',
      ),
      ['Wi-Fi', 'Thunderbolt Bridge'],
    );
  });

  test(
    'macOS desktop core launches bpb-core with no wintun requirement',
    () async {
      final dir = await Directory.systemTemp.createTemp('bpb-macos-core-');
      addTearDown(() => dir.delete(recursive: true));
      for (final name in ['bpb-core', 'geoip.dat', 'geosite.dat']) {
        await File('${dir.path}/$name').writeAsString('x');
      }
      final process = _FakeCoreProcess();
      String? launched;
      final core = DesktopCore.forTesting(
        dir.path,
        (executable, arguments, {workingDirectory}) async {
          launched = executable;
          return process;
        },
        platformLabel: 'macOS',
        executableName: 'bpb-core',
        tunFile: null,
      );
      await core.start(
        {'inbounds': <Object?>[]},
        proxyOnly: true,
        verify: false,
      );
      expect(launched, endsWith('/bpb-core'));
      await core.stop();
    },
  );
}

/// Minimal core: answers every JSON request with an empty result, except the
/// state poll, which reports no events until stop.
class _FakeCoreProcess extends Fake implements Process {
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _error = StreamController<List<int>>();
  final _exit = Completer<int>();
  bool _stopped = false;
  late final _stdin = IOSink(_input.sink);

  _FakeCoreProcess() {
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) async {
            final request = jsonDecode(line) as Map<String, dynamic>;
            final method = request['method'];
            if (method == 'vpn.poll' && !_stopped) {
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            if (method == 'vpn.stop') _stopped = true;
            final data = method == 'vpn.poll'
                ? {
                    'events': _stopped
                        ? [
                            {'state': 'disconnected'},
                          ]
                        : <Object?>[],
                  }
                : <String, Object?>{};
            if (!_output.isClosed) {
              _output.add(
                utf8.encode(
                  '${jsonEncode({'id': request['id'], 'success': true, 'data': data})}\n',
                ),
              );
            }
          },
          onDone: () {
            _output.close();
            _error.close();
            if (!_exit.isCompleted) _exit.complete(0);
          },
        );
  }

  @override
  Stream<List<int>> get stdout => _output.stream;
  @override
  Stream<List<int>> get stderr => _error.stream;
  @override
  IOSink get stdin => _stdin;
  @override
  int get pid => 4242;
  @override
  Future<int> get exitCode => _exit.future;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exit.isCompleted) _exit.complete(1);
    return true;
  }
}
