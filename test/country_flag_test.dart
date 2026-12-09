import 'package:bpb/ui/country_flag.dart';
import 'package:country_flags/country_flags.dart' as cf;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget wrap(Widget child) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: child),
      );

  testWidgets('country flags use the shared country_flags renderer',
      (tester) async {
    await tester.pumpWidget(
      wrap(const CountryFlag(countryCode: 'US')),
    );

    expect(find.byType(cf.CountryFlag), findsOneWidget);
  });

  testWidgets('accepts lowercase country codes', (tester) async {
    await tester.pumpWidget(
      wrap(const CountryFlag(countryCode: 'us')),
    );

    expect(find.byType(cf.CountryFlag), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('applies the requested size', (tester) async {
    await tester.pumpWidget(
      wrap(const CountryFlag(countryCode: 'DE', width: 40, height: 30)),
    );

    expect(tester.getSize(find.byType(cf.CountryFlag)), const Size(40, 30));
  });
}