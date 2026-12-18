import 'dart:async';

import 'package:bpb/services/windows/system_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('concurrent restores share a single operation', () async {
    var calls = 0;
    final done = Completer<void>();
    final controller = SystemProxyController(
      setSettings: (_) async {},
      restoreSettings: () {
        calls++;
        return done.future;
      },
    );

    final first = controller.restore();
    final second = controller.restore();

    expect(identical(first, second), isTrue);
    expect(calls, 1);
    done.complete();
    await first;
    await second;
    expect(calls, 1);
  });

  test('set waits for an in-flight restore before applying the port', () async {
    final events = <String>[];
    final done = Completer<void>();
    final controller = SystemProxyController(
      setSettings: (port) async => events.add('set:$port'),
      restoreSettings: () {
        events.add('restore:start');
        return done.future.then((_) => events.add('restore:end'));
      },
    );

    final restore = controller.restore();
    final set = controller.set(10808);
    await Future<void>.delayed(Duration.zero);
    expect(events, ['restore:start']);

    done.complete();
    await restore;
    await set;
    expect(events, ['restore:start', 'restore:end', 'set:10808']);
  });

  test('a later restore runs again after the previous one completed', () async {
    var calls = 0;
    final controller = SystemProxyController(
      setSettings: (_) async {},
      restoreSettings: () async => calls++,
    );

    await controller.restore();
    await controller.restore();

    expect(calls, 2);
  });

  test('a failing restore clears the slot and propagates its error', () async {
    var calls = 0;
    final controller = SystemProxyController(
      setSettings: (_) async {},
      restoreSettings: () async {
        calls++;
        throw StateError('bad backup');
      },
    );

    await expectLater(controller.restore(), throwsStateError);
    await expectLater(controller.restore(), throwsStateError);
    expect(calls, 2);
  });

  test('a failing in-flight restore does not prevent set', () async {
    final events = <String>[];
    final done = Completer<void>();
    final controller = SystemProxyController(
      setSettings: (port) async => events.add('set:$port'),
      restoreSettings: () {
        events.add('restore');
        return done.future;
      },
    );

    final restore = controller.restore();
    final set = controller.set(10808);
    done.completeError(StateError('bad backup'));

    await expectLater(restore, throwsStateError);
    await set;
    expect(events, ['restore', 'set:10808']);
  });
}
