import 'package:flutter/services.dart';

import '../../models/settings.dart';
import '../vpn_channel.dart' show VpnStatus;

/// The Windows notification-area icon. The native runner owns the icon and its
/// menu; this class passes the menu labels and the current state to it and
/// forwards menu clicks to the app.
///
/// Nothing is initialized until [init] is called, which only happens on
/// Windows. A missing native handler (other platforms, or unsupported runner)
/// is ignored.
class WindowsTray {
  WindowsTray._();

  static const _channel = MethodChannel('bpb/tray');

  static bool _handlerRegistered = false;
  static void Function(String action)? _onAction;
  static String? _lastStatus;
  static String? _lastMode;
  static String? _lastTheme;

  static Future<void> init({
    required Map<AppMode, String> labels,
    required void Function(String action) onAction,
  }) async {
    _onAction = onAction;
    if (!_handlerRegistered) {
      _channel.setMethodCallHandler(_onMethodCall);
      _handlerRegistered = true;
    }
    await _send('init', {
      'labels': {
        for (final entry in labels.entries) entry.key.name: entry.value,
      },
    });
  }

  static Future<void> _onMethodCall(MethodCall call) async {
    if (call.method != 'menuAction') return;
    final arguments = call.arguments;
    if (arguments is! Map) return;
    final action = arguments['action'];
    if (action is String && action.isNotEmpty) _onAction?.call(action);
  }

  /// Updates the menu label (Connect / Disconnect) and the checked mode.
  /// Repeated calls with the same values are ignored.
  static Future<void> setState({
    required VpnStatus status,
    required AppMode mode,
  }) async {
    if (status.name == _lastStatus && mode.name == _lastMode) return;
    _lastStatus = status.name;
    _lastMode = mode.name;
    await _send('setState', {'status': _lastStatus, 'mode': _lastMode});
  }

  /// Keeps the native menu in step with the app's theme mode: "system"
  /// follows Windows, "light"/"dark" force one.
  static Future<void> setTheme(String theme) async {
    if (theme == _lastTheme) return;
    _lastTheme = theme;
    await _send('setTheme', {'theme': theme});
  }

  /// Asks the native runner to end its message loop after the app has stopped.
  static Future<void> quit() => _send('quit', const {});

  static Future<void> _send(
    String method,
    Map<String, Object?> arguments,
  ) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // The tray is a Windows-only feature.
    }
  }
}
