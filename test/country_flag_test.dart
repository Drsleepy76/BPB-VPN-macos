import 'package:bpb/ui/country_flag.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:twemoji_flags/twemoji_flags.dart';

void main() {
  testWidgets('country flags use the shared Twemoji renderer', (tester) async {
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: CountryFlag(countryCode: 'US'),
      ),
    );

    final flag = tester.widget<TwemojiFlag>(find.byType(TwemojiFlag));
    expect(flag.countryCode, 'us');
  });
}
