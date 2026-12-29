import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../log_chunk.dart';

/// The cores' log files under `<dataRoot>/BPB VPN` (Windows: %LOCALAPPDATA%,
/// macOS: ~/Library/Application Support).
class DesktopLogs {
  DesktopLogs(String? dataRoot)
    : _directory = dataRoot == null || dataRoot.isEmpty
          ? null
          : Directory('$dataRoot${Platform.pathSeparator}BPB VPN');

  static const names = ['xray', 'tor', 'psiphon'];

  /// How much one read returns at most; a long log comes in several reads (this is the size of
  /// a message, not a limit of the log).
  static const chunkBytes = 1024 * 1024;

  /// How much of the first line identifies the file (see [LogChunk.head]).
  static const _headBytes = 64;

  final Directory? _directory;

  File _file(String name) {
    if (!names.contains(name)) throw ArgumentError.value(name, 'name');
    final directory = _directory;
    if (directory == null) {
      throw StateError(
        'An application data directory is required for BPB logs.',
      );
    }
    return File('${directory.path}${Platform.pathSeparator}$name.log');
  }

  String get directoryPath {
    final directory = _directory;
    if (directory == null) {
      throw StateError(
        'An application data directory is required for BPB logs.',
      );
    }
    return directory.path;
  }

  Future<void> clear() async {
    final directory = _directory;
    if (directory == null) {
      throw StateError(
        'An application data directory is required for BPB logs.',
      );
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

  /// The whole lines of the log after [offset] bytes (0: from the start), at most about [limit]
  /// bytes. [head] is the [LogChunk.head] of the previous read: when the file no longer starts
  /// with it, or is shorter than [offset], it was emptied and rewritten, and the read starts over
  /// from the beginning with [LogChunk.reset] set. A last line that is not finished is left for
  /// the next read.
  Future<LogChunk> readFrom(
    String name, {
    int offset = 0,
    String head = '',
    int limit = chunkBytes,
  }) async {
    final file = _file(name);
    if (!await file.exists()) {
      return LogChunk(text: '', offset: 0, head: '', reset: offset > 0);
    }
    final handle = await file.open();
    try {
      final length = await handle.length();
      var start = offset;
      var reset = false;
      if (start > length || (start > 0 && !await _startsWith(handle, head))) {
        start = 0;
        reset = true;
      }

      // A line longer than the window makes the window grow until it holds a line break.
      var window = limit;
      late Uint8List bytes;
      var end = 0;
      while (true) {
        final want = start + window < length ? window : length - start;
        await handle.setPosition(start);
        bytes = await handle.read(want);
        final newline = bytes.lastIndexOf(10);
        if (newline >= 0) {
          end = newline + 1;
          break;
        }
        if (start + bytes.length >= length) break; // an unfinished last line
        window *= 2;
      }

      if (end == 0) {
        return LogChunk(
          text: '',
          offset: start,
          head: start == 0 ? '' : head,
          reset: reset,
        );
      }
      final consumed = Uint8List.sublistView(bytes, 0, end);
      return LogChunk(
        text: utf8.decode(consumed, allowMalformed: true),
        offset: start + end,
        head: start == 0 ? _headOf(consumed) : head,
        reset: reset,
      );
    } finally {
      await handle.close();
    }
  }

  /// Hex of the first line, up to [_headBytes] bytes, with its line break when it fits.
  static String _headOf(Uint8List bytes) {
    // [bytes] are whole lines, so there is a line break in it.
    final newline = bytes.indexOf(10);
    final count = newline + 1 <= _headBytes ? newline + 1 : _headBytes;
    return [
      for (final byte in bytes.sublist(0, count))
        byte.toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// The file starts with the bytes [head] (hex) stands for; false when [head] is empty.
  static Future<bool> _startsWith(RandomAccessFile handle, String head) async {
    if (head.isEmpty || head.length.isOdd) return false;
    final expected = [
      for (var i = 0; i < head.length; i += 2)
        int.parse(head.substring(i, i + 2), radix: 16),
    ];
    await handle.setPosition(0);
    final actual = await handle.read(expected.length);
    if (actual.length != expected.length) return false;
    for (var i = 0; i < expected.length; i++) {
      if (actual[i] != expected[i]) return false;
    }
    return true;
  }
}
