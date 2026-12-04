import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

class WindowsLogs {
  WindowsLogs(String? dataRoot)
    : _directory = dataRoot == null || dataRoot.isEmpty
          ? null
          : Directory('$dataRoot${Platform.pathSeparator}BPB VPN');

  static const names = ['xray', 'tor', 'psiphon'];
  static const _tailBytes = 64 * 1024;
  final Directory? _directory;
  Future<void> _queue = Future.value();
  Object? _writeError;

  File _file(String name) {
    if (!names.contains(name)) throw ArgumentError.value(name, 'name');
    final directory = _directory;
    if (directory == null) {
      throw StateError('LOCALAPPDATA is required for Windows logs.');
    }
    return File('${directory.path}${Platform.pathSeparator}$name.log');
  }

  String get xrayPath => _file('xray').path;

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

  void append(String name, String text) {
    unawaited(
      _serial(() async {
        try {
          await _file(name).writeAsString(text, mode: FileMode.append);
        } on FileSystemException catch (error) {
          _writeError = error;
          debugPrint('Windows log write failed: $error');
        }
      }),
    );
  }

  void _checkWrites() {
    if (_writeError != null) {
      throw StateError('Windows log write failed: $_writeError');
    }
  }

  Future<void> flush() => _serial(() async => _checkWrites());

  Future<void> clear() => _serial(() async {
    final directory = _directory;
    if (directory == null) {
      throw StateError('LOCALAPPDATA is required for Windows logs.');
    }
    await directory.create(recursive: true);
    for (final name in names) {
      await _file(name).writeAsString('');
    }
    _writeError = null;
  });

  Future<Map<String, int>> sizes() => _serial(() async {
    _checkWrites();
    final sizes = <String, int>{};
    for (final name in names) {
      final file = _file(name);
      sizes[name] = await file.exists() ? await file.length() : 0;
    }
    return sizes;
  });

  Future<String> read(String name) => _serial(() async {
    _checkWrites();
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
  });
}
