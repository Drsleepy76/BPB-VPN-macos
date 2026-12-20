import 'dart:ui' as ui;

import 'package:bpb/models/settings.dart';
import 'package:bpb/state/app_state.dart';
import 'package:bpb/ui/chain_proxies_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

class _ChainState extends AppState {
  _ChainState(String link)
    : _profile = Profile(
        chains: [ChainProxy(id: 'a', name: 'Test chain', link: link)],
      );

  final Profile _profile;

  @override
  Profile get profile => _profile;
}

void main() {
  for (final (width, link) in [
    (800.0, 'vless://id@example.org:443'),
    (800.0, 'vless://id@example.org:443?path=${'a' * 800}'),
    (320.0, 'vless://id@example.org:443?path=${'a' * 800}'),
  ]) {
    testWidgets(
      'QR retains its white margin with ${link.length} characters at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 700);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final state = _ChainState(link);
        addTearDown(state.dispose);
        await tester.pumpWidget(
          RepaintBoundary(
            key: const ValueKey('screen'),
            child: AppScope(
              state: state,
              child: const MaterialApp(home: ChainProxiesPage()),
            ),
          ),
        );
        await tester.tap(find.byTooltip('QR code'));
        await tester.pumpAndSettle();

        final qr = find.byType(QrImageView);
        final background = find
            .ancestor(of: qr, matching: find.byType(ClipRRect))
            .first;
        final rect = tester.getRect(background);
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('screen')),
        );
        final image = (await tester.runAsync(() => boundary.toImage()))!;
        addTearDown(image.dispose);
        final pixels = (await tester.runAsync(
          () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
        ))!;
        var minX = rect.width.toInt(), minY = rect.height.toInt();
        var maxX = -1, maxY = -1;
        for (var y = 0; y < rect.height.toInt(); y++) {
          for (var x = 0; x < rect.width.toInt(); x++) {
            final index =
                ((rect.top.toInt() + y) * image.width + rect.left.toInt() + x) *
                4;
            if (pixels.getUint8(index) < 128 &&
                pixels.getUint8(index + 1) < 128 &&
                pixels.getUint8(index + 2) < 128) {
              if (x < minX) minX = x;
              if (y < minY) minY = y;
              if (x > maxX) maxX = x;
              if (y > maxY) maxY = y;
            }
          }
        }
        expect(minX, 12);
        expect(minY, 12);
        expect(maxX, rect.width.toInt() - 13);
        expect(maxY, rect.height.toInt() - 13);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
