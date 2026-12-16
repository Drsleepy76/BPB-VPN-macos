import 'dart:convert';
import 'dart:io';

class WindowsLogs {
  WindowsLogs(String? dataRoot)
    : _directory = dataRoot == null || dataRoot.isEmpty
          ? null
          : Directory('$dataRoot${Platform.pathSeparator}BPB VPN');

  static const names = ['xray', 'tor', 'psiphon'];
  static const _tailBytes = 64 * 1024;
  final Directory? _directory;

  File _file(String name) {
    if (!names.contains(name)) throw ArgumentError.value(name, 'name');
    final directory = _directory;
    if (directory == null) {
      throw StateError('LOCALAPPDATA is required for Windows logs.');
    }
    return File('${directory.path}${Platform.pathSeparator}$name.log');
  }

  String get directoryPath {
    final directory = _directory;
    if (directory == null) {
      throw StateError('LOCALAPPDATA is required for Windows logs.');
    }
    return directory.path;
  }

  Future<void> clear() async {
    final directory = _directory;
    if (directory == null) {
      throw StateError('LOCALAPPDATA is required for Windows logs.');
    }
    await directory.create(recursive: true);
    for (final name in names) {
      await _file(name).writeAsString('');
    }
  }

  Future<Map<String, int>> sizes() async {
    final sizes = <String, int>{};
    for (final name in names) {
      final file = _file(name);
      sizes[name] = await file.exists() ? await file.length() : 0;
    }
    return sizes;
  }

  Future<String> read(String name) async {
    final file = _file(name);
    if (!await file.exists()) return '';
    final handle = await file.open();
    try {
      final length = await handle.length();
      final start = length > _tailBytes ? length - _tailBytes : 0;
      await handle.setPosition(start);
      final text = utf8.decode(
        await handle.read(length - start),
        allowMalformed: true,
      );
      if (start == 0) return text;
      final newline = text.indexOf('\n');
      return newline < 0 ? text : text.substring(newline + 1);
    } finally {
      await handle.close();
    }
  }
}