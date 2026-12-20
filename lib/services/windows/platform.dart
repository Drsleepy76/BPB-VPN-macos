import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:pointycastle/export.dart';

import '../mitm_ca.dart';

/// What the Android service does through platform channels, on Windows: the app's files, file
/// dialogs, the browser, the MITM certificate and the system proxy.
class WindowsPlatform {
  WindowsPlatform._();

  static final directory = File(Platform.resolvedExecutable).parent.path;
  static final _dataDirectory =
      '${Platform.environment['LOCALAPPDATA']}\\BPB VPN';

  static String _file(String name) => '$directory\\$name';

  /// The PowerShell scripts, shipped next to the exe as Flutter assets (see pubspec.yaml).
  static String get _scripts =>
      _file('data\\flutter_assets\\lib\\services\\windows\\scripts');

  /// Runs `scripts/[name]` with [arguments] and returns what it wrote to stdout.
  static Future<String> _script(
    String name, [
    List<String> arguments = const [],
  ]) async {
    final result = await Process.run(
      'powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-STA',
        '-WindowStyle',
        'Hidden',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        '$_scripts\\$name',
        ...arguments,
      ],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      final detail = '${result.stderr}'.trim();
      throw PlatformException(
        code: 'powershell',
        message: detail.isEmpty
            ? 'PowerShell failed (${result.exitCode})'
            : detail,
      );
    }
    return '${result.stdout}'.trim();
  }

  static Future<String?> _dialog(String kind, String initial) async {
    final path = await _script('dialog.ps1', [
      '-Kind',
      kind,
      if (initial.isNotEmpty) ...['-Initial', initial],
    ]);
    return path.isEmpty ? null : path;
  }

  static Future<bool> openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
      return false;
    }
    final result = await Process.run('rundll32.exe', [
      'url.dll,FileProtocolHandler',
      uri.toString(),
    ]);
    return result.exitCode == 0;
  }

  static Future<String?> saveFile({
    required String name,
    required String content,
  }) async {
    final path = await _dialog('Save', name);
    if (path == null) return null;
    await File(path).writeAsString(content);
    return path;
  }

  static Future<({String name, String content})?> pickFile() async {
    final path = await _dialog('Open', '');
    if (path == null) return null;
    return (
      name: path.split('\\').last,
      content: await File(path).readAsString(),
    );
  }

  static String? _version;

  /// The version Flutter put into the exe from pubspec.yaml, without the +build number.
  static Future<String> appVersion() async => _version ??= (await _script(
    'util.ps1',
    ['-Action', 'Version', '-Path', Platform.resolvedExecutable],
  )).split('+').first;

  static Future<bool> mitmCaExists() async =>
      await File(_file(MitmCa.certFile)).exists() &&
      await File(_file(MitmCa.keyFile)).exists();

  static Future<void> saveMitmCa(MitmCa ca) async {
    await File(_file(MitmCa.certFile)).writeAsString(ca.cert);
    await File(_file(MitmCa.keyFile)).writeAsString(ca.key);
  }

  /// Adds the certificate to the current user's trusted roots; Windows asks the user to confirm.
  static Future<String> installMitmCa() async {
    final result = await Process.run('certutil.exe', [
      '-user',
      '-addstore',
      '-f',
      'Root',
      _file(MitmCa.certFile),
    ]);
    if (result.exitCode != 0) {
      throw PlatformException(
        code: 'certutil',
        message: 'Windows did not install the certificate (not confirmed?)',
      );
    }
    return 'Certificate installed. Restart your browser to use it.';
  }

  static Future<bool> isAdministrator() async {
    final result = await _script('util.ps1', ['-Action', 'IsAdmin']);
    return result.toLowerCase() == 'true';
  }

  /// Starts a new copy of this app elevated (UAC prompt). False when the user declined the prompt
  /// or it failed; the caller quits this copy only on true.
  static Future<bool> startElevated() async {
    final exe = Platform.resolvedExecutable.replaceAll("'", "''");
    final dir = directory.replaceAll("'", "''");
    final result = await Process.run('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-Command',
      "Start-Process -FilePath '$exe' -WorkingDirectory '$dir' -Verb RunAs",
    ]);
    return result.exitCode == 0;
  }

  /// Downloads the official portable release and hands replacement to a detached updater.
  /// The helper waits for this process to exit before touching the running application files.
  static Future<void> installPortableUpdate(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        !RegExp(r'-windows-(x64|arm64)\.zip$').hasMatch(uri.path)) {
      throw PlatformException(
        code: 'update_url',
        message: 'The Windows update link is not a trusted portable release.',
      );
    }

    final installDirectory = Directory(directory);
    final probe = File(
      '${installDirectory.path}\\.bpb-write-check-${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await probe.writeAsString('write check', flush: true);
      await probe.delete();
    } on FileSystemException {
      throw PlatformException(
        code: 'update_permissions',
        message: 'BPB cannot update this folder. Move the portable app to a folder you can write to, then retry.',
      );
    }

    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData == null || localAppData.isEmpty) {
      throw PlatformException(
        code: 'update_storage',
        message: 'Windows local application data is unavailable.',
      );
    }
    final updateDirectory = Directory('$localAppData\\BPB VPN\\update');
    await updateDirectory.create(recursive: true);
    final archive = File('${updateDirectory.path}\\windows-update.zip');
    final client = http.Client();
    try {
      final response = await client
          .send(http.Request('GET', uri))
          .timeout(const Duration(minutes: 5));
      if (response.statusCode != 200) {
        throw PlatformException(
          code: 'update_download',
          message: 'GitHub returned HTTP ${response.statusCode}.',
        );
      }
      final length = response.contentLength;
      if (length != null && length > 1024 * 1024 * 1024) {
        throw PlatformException(
          code: 'update_size',
          message: 'The Windows update archive is unexpectedly large.',
        );
      }
      final sink = archive.openWrite();
      var received = 0;
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(minutes: 2),
        )) {
          received += chunk.length;
          if (received > 1024 * 1024 * 1024) {
            throw PlatformException(
              code: 'update_size',
              message: 'The Windows update archive is unexpectedly large.',
            );
          }
          sink.add(chunk);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (received == 0 || (length != null && received != length)) {
        throw PlatformException(
          code: 'update_download',
          message: 'The Windows update download was incomplete.',
        );
      }
    } finally {
      client.close();
    }

    // The updater overwrites the install folder, so it runs from a copy outside it.
    final updater = await File('$_scripts\\apply-update.ps1')
        .copy('${updateDirectory.path}\\apply-update.ps1');

    final result = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      updater.path,
      pid.toString(),
      archive.path,
      installDirectory.path,
      Platform.resolvedExecutable,
    ], mode: ProcessStartMode.detached);
    if (result.pid <= 0) {
      throw PlatformException(
        code: 'update_start',
        message: 'Windows could not start the update helper.',
      );
    }
    exit(0);
  }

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

  static String get _backup => '$_dataDirectory\\system_proxy_backup.json';

  /// Points Windows' system proxy at 127.0.0.1:[port], remembering the previous settings.
  static Future<void> setSystemProxy(int port) => _script('system-proxy.ps1', [
    '-Action',
    'Set',
    '-Backup',
    _backup,
    '-Port',
    '$port',
  ]);

  /// Puts back the system proxy settings saved by [setSystemProxy]; nothing if none were.
  static Future<void> restoreSystemProxy() async {
    if (!await File(_backup).exists()) return;
    await _script('system-proxy.ps1', [
      '-Action',
      'Restore',
      '-Backup',
      _backup,
    ]);
  }
}
