import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:flutter/services.dart';
import 'package:pointycastle/export.dart';

import 'mitm_ca.dart';

/// What the Android service does through platform channels, on Windows: the app's files, file
/// dialogs, the browser, the MITM certificate and the system proxy.
class WindowsPlatform {
  WindowsPlatform._();

  static final directory = File(Platform.resolvedExecutable).parent.path;
  static final _dataDirectory =
      '${Platform.environment['LOCALAPPDATA']}\\BPB VPN';

  static String _file(String name) => '$directory\\$name';

  static Future<String> _powershell(String script) async {
    final encoded = base64Encode(
      Uint8List.fromList([
        for (final unit in script.codeUnits) ...[unit & 0xff, unit >> 8],
      ]),
    );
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
        '-EncodedCommand',
        encoded,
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

  static String _quote(String value) => "'${value.replaceAll("'", "''")}'";

  static Future<String?> _dialog(String kind, String initial) async {
    final path = await _powershell('''
Add-Type -AssemblyName System.Windows.Forms
[Console]::OutputEncoding = [Text.Encoding]::UTF8
\$owner = New-Object System.Windows.Forms.Form
\$owner.TopMost = \$true
\$dialog = New-Object System.Windows.Forms.${kind}FileDialog
\$dialog.Filter = 'JSON files (*.json)|*.json|All files (*.*)|*.*'
${kind == 'Save' ? '\$dialog.FileName = ${_quote(initial)}' : ''}
if (\$dialog.ShowDialog(\$owner) -eq 'OK') { [Console]::Out.Write(\$dialog.FileName) }
''');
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

  /// The version Flutter put into the exe from pubspec.yaml.
  static Future<String> appVersion() async => _version ??= await _powershell(
    '(Get-Item -LiteralPath ${_quote(Platform.resolvedExecutable)}).VersionInfo.ProductVersion',
  );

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
    final result = await _powershell(
      r'([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)',
    );
    return result.toLowerCase() == 'true';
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

    final updater = File('${updateDirectory.path}\\apply-update.ps1');
    await updater.writeAsString(r'''
param([int]$ProcessId, [string]$Archive, [string]$InstallDirectory, [string]$Executable)
$ErrorActionPreference = 'Stop'
try {
  Wait-Process -Id $ProcessId -ErrorAction SilentlyContinue
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($Archive)
  try {
    foreach ($entry in $zip.Entries) {
      if ([IO.Path]::IsPathRooted($entry.FullName) -or
          $entry.FullName -split '[/\\]' -contains '..') {
        throw 'The update archive contains an unsafe path.'
      }
    }
  } finally { $zip.Dispose() }
  $stage = Join-Path $env:TEMP ('bpb-update-' + [guid]::NewGuid().ToString('N'))
  Expand-Archive -LiteralPath $Archive -DestinationPath $stage
  if (-not (Test-Path -LiteralPath (Join-Path $stage 'bpb.exe') -PathType Leaf)) {
    throw 'The archive does not contain bpb.exe.'
  }
  Copy-Item -Path (Join-Path $stage '*') -Destination $InstallDirectory -Recurse -Force
  Start-Process -FilePath $Executable -WorkingDirectory $InstallDirectory
  Remove-Item -LiteralPath $stage -Recurse -Force
  Remove-Item -LiteralPath $Archive -Force
} catch {
  Add-Type -AssemblyName PresentationFramework
  [System.Windows.MessageBox]::Show("BPB could not apply the update: $($_.Exception.Message)", 'BPB update') | Out-Null
  if ($stage -and (Test-Path -LiteralPath $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force }
}
''', flush: true);

    final result = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      updater.path,
      '${pid}',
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

  static const _proxyRegistry =
      r'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  static const _notify = r'''
Add-Type -Namespace BPB -Name Wininet -MemberDefinition '[DllImport("wininet.dll")] public static extern bool InternetSetOption(IntPtr h, int o, IntPtr b, int l);'
[void][BPB.Wininet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
[void][BPB.Wininet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
''';

  static String get _backup => '$_dataDirectory\\system_proxy_backup.json';

  /// Points Windows' system proxy at 127.0.0.1:[port], remembering the previous settings.
  static Future<void> setSystemProxy(int port) => _powershell('''
\$key = ${_quote(_proxyRegistry)}
\$backup = ${_quote(_backup)}
if (-not (Test-Path -LiteralPath \$backup)) {
  \$p = Get-ItemProperty -LiteralPath \$key
  New-Item -ItemType Directory -Force -Path (Split-Path \$backup) | Out-Null
  @{ enable = \$p.ProxyEnable; server = \$p.ProxyServer; override = \$p.ProxyOverride } | ConvertTo-Json | Set-Content -LiteralPath \$backup
}
Set-ItemProperty -LiteralPath \$key -Name ProxyEnable -Value 1
Set-ItemProperty -LiteralPath \$key -Name ProxyServer -Value '127.0.0.1:$port'
Set-ItemProperty -LiteralPath \$key -Name ProxyOverride -Value 'localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.2*;172.30.*;172.31.*;192.168.*;<local>'
$_notify''');

  /// Puts back the system proxy settings saved by [setSystemProxy]; nothing if none were.
  static Future<void> restoreSystemProxy() async {
    if (!await File(_backup).exists()) return;
    await _powershell('''
\$key = ${_quote(_proxyRegistry)}
\$backup = ${_quote(_backup)}
\$old = Get-Content -LiteralPath \$backup -Raw | ConvertFrom-Json
Set-ItemProperty -LiteralPath \$key -Name ProxyEnable -Value ([int]\$old.enable)
if (\$old.server) { Set-ItemProperty -LiteralPath \$key -Name ProxyServer -Value \$old.server } else { Remove-ItemProperty -LiteralPath \$key -Name ProxyServer -ErrorAction SilentlyContinue }
if (\$old.override) { Set-ItemProperty -LiteralPath \$key -Name ProxyOverride -Value \$old.override } else { Remove-ItemProperty -LiteralPath \$key -Name ProxyOverride -ErrorAction SilentlyContinue }
Remove-Item -LiteralPath \$backup
$_notify''');
  }
}
