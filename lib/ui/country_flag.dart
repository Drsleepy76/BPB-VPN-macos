import 'package:flutter/widgets.dart';
import 'package:country_flags/country_flags.dart' as cf;

/// A platform-independent country flag using bundled SVG artwork.
class CountryFlag extends StatelessWidget {
  final String countryCode;
  final double width;
  final double height;
  final cf.Shape shape;

  const CountryFlag({
    super.key,
    required this.countryCode,
    this.width = 18,
    this.height = 14,
    this.shape = const cf.RoundedRectangle(3),
  });

  @override
  Widget build(BuildContext context) => cf.CountryFlag.fromCountryCode(
        countryCode.toUpperCase(),
        theme: cf.ImageTheme(
          width: width,
          height: height,
          shape: shape,
        ),
      );
}