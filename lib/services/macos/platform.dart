import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:pointycastle/export.dart';

import '../mitm_ca.dart';

/// What the Android service does through platform channels, on macOS: the app's files, file
/// dialogs, the browser, the MITM certificate and the system proxy. Mirrors WindowsPlatform.
///
/// The core and its geo files sit next to the app executable (Contents/MacOS in the .app
/// bundle, staged by scripts/build_macos.py); writable data goes to
/// ~/Library/Application Support/BPB VPN.
class MacosPlatform {
  MacosPlatform._();

  static final directory = File(Platform.resolvedExecutable).parent.path;

  static String get dataDirectory {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw PlatformException(
        code: 'home',
        message: 'HOME is required for BPB data on macOS.',
      );
    }
    return '$home/Library/Application Support/BPB VPN';
  }

  static String _file(String name) => '$directory/$name';
  static String _dataFile(String name) => '$dataDirectory/$name';

  static Future<ProcessResult> _run(
    String executable,
    List<String> arguments, {
    String code = 'process',
  }) async {
    final result = await Process.run(
      executable,
      arguments,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      final detail = '${result.stderr}'.trim();
      throw PlatformException(
        code: code,
        message: detail.isEmpty
            ? '$executable failed (${result.exitCode})'
            : detail,
      );
    }
    return result;
  }

  static Future<bool> openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
      return false;
    }
    final result = await Process.run('open', [uri.toString()]);
    return result.exitCode == 0;
  }

  /// Runs an AppleScript and returns its result; null when the user cancels a dialog.
  static Future<String?> _osascript(String script) async {
    final result = await Process.run(
      'osascript',
      ['-e', script],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      // -128 is "User canceled" in AppleScript dialogs.
      if ('${result.stderr}'.contains('-128')) return null;
      throw PlatformException(
        code: 'osascript',
        message: '${result.stderr}'.trim(),
      );
    }
    final out = '${result.stdout}'.trim();
    return out.isEmpty ? null : out;
  }

  static String _quoted(String value) =>
      '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

  static Future<String?> saveFile({
    required String name,
    required String content,
  }) async {
    final path = await _osascript(
      'POSIX path of (choose file name with prompt "Save" '
      'default name ${_quoted(name)})',
    );
    if (path == null) return null;
    await File(path).writeAsString(content);
    return path;
  }

  static Future<({String name, String content})?> pickFile() async {
    final path = await _osascript(
      'POSIX path of (choose file with prompt "Open")',
    );
    if (path == null) return null;
    return (
      name: path.split('/').last,
      content: await File(path).readAsString(),
    );
  }

  static String? _version;

  /// CFBundleShortVersionString from the bundle's Info.plist (pubspec.yaml's version,
  /// without the +build number).
  static Future<String> appVersion() async {
    if (_version != null) return _version!;
    try {
      final result = await _run('/usr/libexec/PlistBuddy', [
        '-c',
        'Print :CFBundleShortVersionString',
        '$directory/../Info.plist',
      ], code: 'version');
      return _version = '${result.stdout}'.trim().split('+').first;
    } on PlatformException {
      // Running unbundled (flutter run): the version is unknown, updates just won't trigger.
      return _version = '0.0.0';
    }
  }

  static Future<bool> mitmCaExists() async =>
      await File(_dataFile(MitmCa.certFile)).exists() &&
      await File(_dataFile(MitmCa.keyFile)).exists();

  static Future<void> saveMitmCa(MitmCa ca) async {
    await Directory(dataDirectory).create(recursive: true);
    await File(_dataFile(MitmCa.certFile)).writeAsString(ca.cert);
    await File(_dataFile(MitmCa.keyFile)).writeAsString(ca.key);
  }

  /// Adds the certificate to the login keychain's trusted roots; macOS asks the user to
  /// confirm with their password.
  static Future<String> installMitmCa() async {
    final home = Platform.environment['HOME'] ?? '';
    final result = await Process.run('security', [
      'add-trusted-cert',
      '-d',
      '-r',
      'trustRoot',
      '-k',
      '$home/Library/Keychains/login.keychain-db',
      _dataFile(MitmCa.certFile),
    ]);
    if (result.exitCode != 0) {
      throw PlatformException(
        code: 'security',
        message: 'macOS did not install the certificate (not confirmed?)',
      );
    }
    return 'Certificate installed. Restart your browser to use it.';
  }

  /// True only as root (uid 0): TUN mode and SNI Spoof's raw packet injection need root,
  /// an admin account alone is not enough. See PORTING_MACOS.md.
  static Future<bool> isAdministrator() async {
    final result = await Process.run('id', ['-u']);
    return '${result.stdout}'.trim() == '0';
  }

  /// There is no UAC-style relaunch on macOS; the app must be started with sudo from a
  /// terminal (or, later, use a privileged helper). Always false.
  static Future<bool> startElevated() async => false;

  static Future<void> saveGeoAssets(
    Map<String, ({Uint8List data, String sha256})> files,
  ) async {
    for (final entry in files.entries) {
      final hash = SHA256Digest().process(entry.value.data);
      final hex = [for (final b in hash) b.toRadixString(16).padLeft(2, '0')]
          .join();
      if (hex != entry.value.sha256.toLowerCase()) {
        throw PlatformException(
          code: 'checksum',
          message: '${entry.key} failed its checksum',
        );
      }
    }
    final temporary = <File, String>{};
    for (final entry in files.entries) {
      final file = File(_file('${entry.key}.new'));
      await file.writeAsBytes(entry.value.data, flush: true);
      temporary[file] = _file(entry.key);
    }
    try {
      for (final entry in temporary.entries) {
        await entry.key.rename(entry.value);
      }
    } on FileSystemException catch (e) {
      throw PlatformException(
        code: 'geo',
        message:
            'Disconnect first, then update the geo files (${e.osError?.message ?? e.message})',
      );
    }
  }

  // System proxy, through networksetup. macOS keeps proxy settings per network service
  // (Wi-Fi, Ethernet, …), so every enabled service is pointed at the local proxy and the
  // previous settings of each are backed up for restore.

  static String get _backup => _dataFile('system_proxy_backup.json');

  static const _proxyKinds = {
    'web': ('-getwebproxy', '-setwebproxy', '-setwebproxystate'),
    'secureWeb': (
      '-getsecurewebproxy',
      '-setsecurewebproxy',
      '-setsecurewebproxystate',
    ),
    'socks': (
      '-getsocksfirewallproxy',
      '-setsocksfirewallproxy',
      '-setsocksfirewallproxystate',
    ),
  };

  static const _bypassDomains = [
    'localhost',
    '127.0.0.0/8',
    '10.0.0.0/8',
    '172.16.0.0/12',
    '192.168.0.0/16',
    '*.local',
  ];

  static Future<List<String>> _networkServices() async {
    final result = await _run('networksetup', [
      '-listallnetworkservices',
    ], code: 'networksetup');
    return parseNetworkServices('${result.stdout}');
  }

  /// Parses `networksetup -listallnetworkservices` output, dropping the header note
  /// and disabled services (marked with a leading *).
  static List<String> parseNetworkServices(String output) => output
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty && !line.startsWith('An asterisk'))
      .where((line) => !line.startsWith('*'))
      .toList();

  /// Parses `networksetup -getwebproxy` output: Enabled/Server/Port lines.
  static Map<String, Object?> parseNetworkSetupProxy(String output) {
    final values = <String, String>{};
    for (final line in output.split('\n')) {
      final colon = line.indexOf(':');
      if (colon > 0) {
        values[line.substring(0, colon).trim()] = line
            .substring(colon + 1)
            .trim();
      }
    }
    return {
      'enabled': values['Enabled']?.toLowerCase() == 'yes',
      'server': values['Server'] ?? '',
      'port': int.tryParse(values['Port'] ?? '') ?? 0,
    };
  }

  static Future<Map<String, Object?>> _readServiceProxy(String service) async {
    final proxies = <String, Object?>{};
    for (final entry in _proxyKinds.entries) {
      final result = await _run('networksetup', [
        entry.value.$1,
        service,
      ], code: 'networksetup');
      proxies[entry.key] = parseNetworkSetupProxy('${result.stdout}');
    }
    final bypass = await _run('networksetup', [
      '-getproxybypassdomains',
      service,
    ], code: 'networksetup');
    proxies['bypass'] = '${bypass.stdout}'
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith("There aren't"))
        .toList();
    return proxies;
  }

  static Future<void> _writeServiceProxy(
    String service,
    Map<String, Object?> proxies,
  ) async {
    for (final entry in _proxyKinds.entries) {
      final proxy = proxies[entry.key];
      if (proxy is! Map) continue;
      final server = '${proxy['server'] ?? ''}';
      final port = (proxy['port'] as num?)?.toInt() ?? 0;
      if (server.isNotEmpty && port > 0) {
        await _run('networksetup', [
          entry.value.$2,
          service,
          server,
          '$port',
        ], code: 'networksetup');
      }
      await _run('networksetup', [
        entry.value.$3,
        service,
        proxy['enabled'] == true ? 'on' : 'off',
      ], code: 'networksetup');
    }
    final bypass = (proxies['bypass'] as List?)?.map((e) => '$e').toList();
    await _run('networksetup', [
      '-setproxybypassdomains',
      service,
      ...?bypass,
      // networksetup needs at least one domain; "Empty" clears the list.
      if (bypass == null || bypass.isEmpty) 'Empty',
    ], code: 'networksetup');
  }

  /// Points every enabled network service's system proxy at 127.0.0.1:[port], remembering
  /// the previous settings (only if no backup exists yet, as on Windows).
  static Future<void> setSystemProxy(int port) async {
    final services = await _networkServices();
    if (services.isEmpty) {
      throw PlatformException(
        code: 'networksetup',
        message: 'No enabled network service found for the system proxy.',
      );
    }
    if (!await File(_backup).exists()) {
      final backup = <String, Object?>{};
      for (final service in services) {
        backup[service] = await _readServiceProxy(service);
      }
      await Directory(dataDirectory).create(recursive: true);
      await File(_backup).writeAsString(jsonEncode(backup));
    }
    final ours = <String, Object?>{
      for (final kind in _proxyKinds.keys)
        kind: {'enabled': true, 'server': '127.0.0.1', 'port': port},
      'bypass': _bypassDomains,
    };
    for (final service in services) {
      await _writeServiceProxy(service, ours);
    }
  }

  /// Puts back the system proxy settings saved by [setSystemProxy]; nothing if none were.
  static Future<void> restoreSystemProxy() async {
    final file = File(_backup);
    if (!await file.exists()) return;
    final backup = jsonDecode(await file.readAsString());
    if (backup is Map) {
      for (final entry in backup.entries) {
        if (entry.value is Map) {
          await _writeServiceProxy(
            '${entry.key}',
            Map<String, Object?>.from(entry.value as Map),
          );
        }
      }
    }
    await file.delete();
  }
}
