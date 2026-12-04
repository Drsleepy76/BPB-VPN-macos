import 'package:flutter/widgets.dart';
import 'package:twemoji_flags/twemoji_flags.dart';

/// A platform-independent country flag using the bundled Twemoji vector artwork.
class CountryFlag extends StatelessWidget {
  final String countryCode;
  final double width;
  final double height;

  const CountryFlag({
    super.key,
    required this.countryCode,
    this.width = 18,
    this.height = 14,
  });

  @override
  Widget build(BuildContext context) => TwemojiFlag(
    countryCode: countryCode.toLowerCase(),
    width: width,
    height: height,
  );
}
