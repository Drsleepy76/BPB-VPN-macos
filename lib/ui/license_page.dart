import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

/// Adds what the core, Psiphon and the bundled binaries and data are made of to Flutter's
/// license page, from the file scripts/gen_licenses.py writes.
void registerBundledLicenses() {
  LicenseRegistry.addLicense(() async* {
    final text = await rootBundle.loadString(
      'assets/licenses/third_party.txt',
    );
    for (final entry in text.split(RegExp('^@@@ ', multiLine: true)).skip(1)) {
      final end = entry.indexOf('\n');
      yield LicenseEntryWithLineBreaks([
        entry.substring(0, end),
      ], entry.substring(end + 1));
    }
  });
}

/// The app's GPL-3.0 license, plus the third-party licenses of bundled packages.
class LicensePageView extends StatelessWidget {
  const LicensePageView({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('License'),
        actions: [
          TextButton(
            onPressed: () =>
                showLicensePage(context: context, applicationName: 'BPB'),
            child: const Text('Third-party'),
          ),
        ],
      ),
      body: FutureBuilder<String>(
        future: rootBundle.loadString('LICENSE'),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'BPB is free software: you can redistribute it and/or modify it under the terms of the '
                  'GNU General Public License as published by the Free Software Foundation, version 3. '
                  'It includes code adapted from BPB-Worker-Panel (GPL-3.0) and uses Xray-core '
                  'and sing-box. BPB is not affiliated with these projects.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                Text(
                  'Country flag artwork: Twemoji (jdecked/twemoji), licensed under CC BY 4.0.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const Divider(height: 32),
                SelectableText(
                  snapshot.data!,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
