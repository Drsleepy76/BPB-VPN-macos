import 'package:bpb/models/settings.dart';
import 'package:bpb/services/vpn_channel.dart' show VpnStatus;
import 'package:bpb/services/windows/tray.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('bpb/tray');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Map<String, String> labels() => {
    for (final mode in AppMode.values) mode.name: mode.label,
  };

  test('init sends the three mode labels to the native tray', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await WindowsTray.init(
      labels: {for (final mode in AppMode.values) mode: mode.label},
      onAction: (_) {},
    );

    expect(calls.map((call) => call.method), ['init']);
    expect(calls.single.arguments, {'labels': labels()});
  });

  test('a native menu action reaches the callback', () async {
    messenger.setMockMethodCallHandler(channel, null);
    final actions = <String>[];
    await WindowsTray.init(
      labels: {for (final mode in AppMode.values) mode: mode.label},
      onAction: actions.add,
    );

    await messenger.handlePlatformMessage(
      'bpb/tray',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('menuAction', {'action': 'exit'}),
      ),
      (_) {},
    );

    expect(actions, ['exit']);
  });

  test('setState sends status and mode only when they change', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await WindowsTray.setState(status: VpnStatus.connecting, mode: AppMode.vpn);
    await WindowsTray.setState(status: VpnStatus.connecting, mode: AppMode.vpn);
    await WindowsTray.setState(
      status: VpnStatus.connected,
      mode: AppMode.systemProxy,
    );

    expect(calls.map((call) => call.method), ['setState', 'setState']);
    expect(calls.first.arguments, {'status': 'connecting', 'mode': 'vpn'});
    expect(calls.last.arguments, {
      'status': 'connected',
      'mode': 'systemProxy',
    });
  });

  test('setTheme forwards the app theme mode only when it changes', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await WindowsTray.setTheme('system');
    await WindowsTray.setTheme('system');
    await WindowsTray.setTheme('dark');

    expect(calls.map((call) => call.method), ['setTheme', 'setTheme']);
    expect(calls.first.arguments, {'theme': 'system'});
    expect(calls.last.arguments, {'theme': 'dark'});
  });
}
