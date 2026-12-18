import 'package:bpb/state/app_state.dart';
import 'package:bpb/ui/log_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fake log file behind the `bpb/core` channel: reads continue at an offset, a few lines at
/// a time, like the real readers with a small window.
class _FakeLog {
  String content = '';
  int generation = 0;
  int linesPerRead = 40;

  void append(Iterable<String> lines) {
    for (final l in lines) {
      content += '$l\n';
    }
  }

  void restart(Iterable<String> lines) {
    content = '';
    generation++;
    append(lines);
  }

  Object? handle(MethodCall call) {
    switch (call.method) {
      case 'logSizes':
        return <String, int>{'xray': content.length};
      case 'readLog':
        final args = call.arguments as Map;
        final offset = args['offset'] as int;
        final head = args['head'] as String;
        final id = 'g$generation';
        final reset = offset > content.length || (head.isNotEmpty && head != id);
        final from = reset ? 0 : offset;
        var end = from;
        var count = 0;
        while (end < content.length && count < linesPerRead) {
          end = content.indexOf('\n', end) + 1;
          count++;
        }
        return <String, Object?>{
          'text': content.substring(from, end),
          'offset': end,
          'head': content.isEmpty ? '' : id,
          'reset': reset,
        };
    }
    return null;
  }
}

Future<(AppState, _FakeLog)> _open(WidgetTester tester, _FakeLog log) async {
  const channel = MethodChannel('bpb/core');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    channel,
    (call) async => log.handle(call),
  );
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  final state = AppState();
  addTearDown(state.dispose);
  tester.view.physicalSize = const Size(800, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    AppScope(
      state: state,
      child: const MaterialApp(home: LogPage()),
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
  return (state, log);
}

Future<void> _tick(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
  await tester.pump();
  await tester.pump();
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
}

Switch _follow(WidgetTester tester) =>
    tester.widget<Switch>(find.byType(Switch));

void main() {
  testWidgets('shows the log from its first line, over several reads', (
    tester,
  ) async {
    final log = _FakeLog()..append([for (var i = 0; i < 130; i++) 'line $i']);
    await _open(tester, log);
    final list = tester.state<ScrollableState>(find.byType(Scrollable).last);
    // Following: at the end, so the first lines are scrolled away but were loaded.
    expect(list.position.pixels, list.position.maxScrollExtent);
    list.position.jumpTo(0);
    await tester.pump();
    expect(find.text('line 0'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('a long log says it is loading, then shows all of it', (
    tester,
  ) async {
    final wide = 'x' * 2000;
    final log = _FakeLog()
      ..linesPerRead = 20
      ..append([for (var i = 0; i < 100; i++) '$wide $i']);
    await _open(tester, log);
    expect(find.text('Loading logs…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Loading logs…'), findsNothing);
    expect(find.textContaining('$wide 99'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('"No log yet" only once the log was read and is empty', (
    tester,
  ) async {
    final withLines = _FakeLog()..append(['one', 'two']);
    await _open(tester, withLines);
    expect(find.textContaining('No log yet'), findsNothing);
    expect(find.text('two'), findsOneWidget);
    await _close(tester);

    final empty = _FakeLog();
    await _open(tester, empty);
    expect(find.textContaining('No log yet'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('follow keeps the newest line in view', (tester) async {
    final log = _FakeLog()..append([for (var i = 0; i < 100; i++) 'line $i']);
    await _open(tester, log);
    log.append(['newest line']);
    await _tick(tester);
    expect(find.text('newest line'), findsOneWidget);
    expect(_follow(tester).value, isTrue);
    await _close(tester);
  });

  testWidgets('without follow the list stays where it is', (tester) async {
    final log = _FakeLog()..append([for (var i = 0; i < 100; i++) 'line $i']);
    await _open(tester, log);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(_follow(tester).value, isFalse);
    final list = tester.state<ScrollableState>(find.byType(Scrollable).last);
    list.position.jumpTo(0);
    await tester.pump();
    log.append([for (var i = 0; i < 50; i++) 'more $i']);
    await _tick(tester);
    expect(list.position.pixels, 0);
    expect(find.text('line 0'), findsOneWidget);
    expect(find.text('more 49'), findsNothing);
    // Turning it on goes to the end.
    await tester.tap(find.byType(Switch));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.text('more 49'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('scrolling up by hand turns follow off', (tester) async {
    final log = _FakeLog()..append([for (var i = 0; i < 100; i++) 'line $i']);
    await _open(tester, log);
    expect(_follow(tester).value, isTrue);
    await tester.drag(
      find.byType(ListView),
      const Offset(0, 300),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    expect(_follow(tester).value, isFalse);
    await _close(tester);
  });

  testWidgets('a new connection replaces what was shown', (tester) async {
    final log = _FakeLog()..append([for (var i = 0; i < 10; i++) 'old $i']);
    await _open(tester, log);
    expect(find.text('old 9'), findsOneWidget);
    log.restart([for (var i = 0; i < 30; i++) 'new $i']);
    await _tick(tester);
    expect(find.text('old 9'), findsNothing);
    expect(find.text('new 29'), findsOneWidget);
    await _close(tester);
  });

  testWidgets('search narrows the lines, also as new ones come', (
    tester,
  ) async {
    final log = _FakeLog()
      ..append(['alpha one', 'beta two', 'alpha three', 'gamma']);
    await _open(tester, log);
    await tester.tap(find.byTooltip('Search'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pump();
    expect(find.text('alpha one'), findsOneWidget);
    expect(find.text('beta two'), findsNothing);
    log.append(['beta late', 'alpha late']);
    await _tick(tester);
    expect(find.text('alpha late'), findsOneWidget);
    expect(find.text('beta late'), findsNothing);
    await _close(tester);
  });
}
