import 'dart:convert';
import 'dart:io';

import 'package:bpb/services/log_chunk.dart';
import 'package:bpb/services/windows/logs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late WindowsLogs logs;
  late File tor;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bpb-logs-');
    logs = WindowsLogs(directory.path);
    await logs.clear();
    tor = File('${logs.directoryPath}${Platform.pathSeparator}tor.log');
  });

  tearDown(() async {
    for (var attempt = 1; ; attempt++) {
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  /// Reads until nothing new comes, like the log page's first load.
  Future<(String, LogChunk)> readAll({
    int limit = WindowsLogs.chunkBytes,
  }) async {
    final text = StringBuffer();
    var chunk = LogChunk.empty;
    var offset = 0;
    var head = '';
    while (true) {
      chunk = await logs.readFrom(
        'tor',
        offset: offset,
        head: head,
        limit: limit,
      );
      if (chunk.text.isEmpty) return (text.toString(), chunk);
      text.write(chunk.text);
      offset = chunk.offset;
      head = chunk.head;
    }
  }

  test(
    'a log far over 64 KB is read whole, from its first line, in several reads',
    () async {
      final lines = [for (var i = 0; i < 6000; i++) 'line $i ${'x' * 40}'];
      await tor.writeAsString('${lines.join('\n')}\n');
      final (text, _) = await readAll(limit: 4096);
      expect(text, '${lines.join('\n')}\n');
    },
  );

  test('a read after the last one returns only what was appended', () async {
    await tor.writeAsString('first\nsecond\n');
    final first = await logs.readFrom('tor');
    expect(first.text, 'first\nsecond\n');
    expect(first.reset, isFalse);
    await tor.writeAsString('third\n', mode: FileMode.append);
    final next = await logs.readFrom(
      'tor',
      offset: first.offset,
      head: first.head,
    );
    expect(next.text, 'third\n');
    expect(next.reset, isFalse);
    final none = await logs.readFrom(
      'tor',
      offset: next.offset,
      head: next.head,
    );
    expect(none.text, isEmpty);
    expect(none.offset, next.offset);
    expect(none.head, first.head);
  });

  test('a line that is not finished waits for its line break', () async {
    await tor.writeAsString('one\npart');
    final first = await logs.readFrom('tor');
    expect(first.text, 'one\n');
    await tor.writeAsString('ial\n', mode: FileMode.append);
    final next = await logs.readFrom(
      'tor',
      offset: first.offset,
      head: first.head,
    );
    expect(next.text, 'partial\n');
  });

  test('a line longer than the window is returned whole', () async {
    final long = 'y' * 5000;
    await tor.writeAsString('$long\nshort\n');
    final (text, _) = await readAll(limit: 100);
    expect(text, '$long\nshort\n');
  });

  test('multi-byte characters are never split between reads', () async {
    final lines = [for (var i = 0; i < 300; i++) 'ünïcödé 日本語 $i'];
    await tor.writeAsBytes(utf8.encode('${lines.join('\n')}\n'));
    final (text, _) = await readAll(limit: 37);
    expect(text, '${lines.join('\n')}\n');
  });

  test('a file that was emptied and is shorter starts over', () async {
    await tor.writeAsString('old one\nold two\nold three\n');
    final first = await logs.readFrom('tor');
    await logs.clear();
    await tor.writeAsString('new\n');
    final next = await logs.readFrom(
      'tor',
      offset: first.offset,
      head: first.head,
    );
    expect(next.reset, isTrue);
    expect(next.text, 'new\n');
  });

  test(
    'a new connection that already wrote more than before starts over too',
    () async {
      await tor.writeAsString('old first line\nold second\n');
      final first = await logs.readFrom('tor');
      // Emptied by the next connection, and longer than the offset by the time of the next read.
      await tor.writeAsString(
        'new first line\nnew second line, longer than the old ones\nthird\n',
      );
      final next = await logs.readFrom(
        'tor',
        offset: first.offset,
        head: first.head,
      );
      expect(next.reset, isTrue);
      expect(next.text, startsWith('new first line\n'));
      expect(next.text, endsWith('third\n'));
    },
  );

  test(
    'a missing file is empty, and a reset when something was shown',
    () async {
      await tor.delete();
      final fresh = await logs.readFrom('tor');
      expect(fresh.text, isEmpty);
      expect(fresh.reset, isFalse);
      final shown = await logs.readFrom('tor', offset: 10, head: '61');
      expect(shown.reset, isTrue);
    },
  );

  test('a blank first line still identifies the file', () async {
    await tor.writeAsString('\nafter\n');
    final first = await logs.readFrom('tor');
    expect(first.head, isNotEmpty);
    await tor.writeAsString('more\n', mode: FileMode.append);
    final next = await logs.readFrom(
      'tor',
      offset: first.offset,
      head: first.head,
    );
    expect(next.reset, isFalse);
    expect(next.text, 'more\n');
  });

  test('unknown log names are rejected', () async {
    await expectLater(logs.readFrom('../other'), throwsArgumentError);
  });
}
