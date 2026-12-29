import 'dart:convert';

import 'package:http/http.dart' as http;

/// A newer release on GitHub (see [UpdateChecker]).
class AppUpdate {
  final String version;

  /// The release notes in Markdown.
  final String notes;

  /// The release page.
  final String pageUrl;

  /// Matching release download (APK, Windows or macOS archive), or null if none is published.
  final String? downloadUrl;

  /// Backward-compatible Android name used by existing callers.
  final String? apkUrl;

  const AppUpdate({
    required this.version,
    required this.notes,
    required this.pageUrl,
    String? downloadUrl,
    String? apkUrl,
  }) : downloadUrl = downloadUrl ?? apkUrl,
       apkUrl = apkUrl ?? downloadUrl;
}

class UpdateException implements Exception {
  final String message;
  const UpdateException(this.message);

  @override
  String toString() => message;
}

/// Checks the repository's latest release (drafts and pre-releases aren't "latest") against
/// the installed version. Android releases carry APKs per ABI; Windows and macOS releases
/// carry architecture-specific ZIP archives.
class UpdateChecker {
  static const repository = 'bia-pain-bache/BPB-VPN';
  static const _latest =
      'https://api.github.com/repos/$repository/releases/latest';

  final http.Client client;
  const UpdateChecker(this.client);

  /// The newer release, or null when [installed] is the latest. [abis]: the phone's, preferred
  /// first. Desktop passes e.g. `windows-x64` or `macos-arm64`.
  Future<AppUpdate?> check({
    required String installed,
    required List<String> abis,
  }) async {
    final http.Response res;
    try {
      res = await client
          .get(
            Uri.parse(_latest),
            headers: {'Accept': 'application/vnd.github+json'},
          )
          .timeout(const Duration(seconds: 20));
    } catch (e) {
      throw UpdateException("Can't reach GitHub: $e");
    }
    if (res.statusCode == 404) {
      throw const UpdateException(
        'GitHub returned 404. The repository may be private or have no published release; update status is unknown.',
      );
    }
    if (res.statusCode != 200) {
      throw UpdateException('GitHub answered HTTP ${res.statusCode}');
    }
    final Map<String, dynamic> json;
    try {
      json = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      throw const UpdateException('Unexpected answer from GitHub');
    }
    final version = '${json['tag_name'] ?? ''}'.replaceFirst(RegExp('^v'), '');
    if (compareVersions(version, installed) <= 0) return null;
    final assets = (json['assets'] as List? ?? const []).whereType<Map>();
    String? downloadUrl;
    for (final abi in abis) {
      final suffix = (abi.startsWith('windows-') || abi.startsWith('macos-'))
          ? '-$abi.zip'
          : '-$abi.apk';
      downloadUrl = assets
          .where((a) => '${a['name']}'.endsWith(suffix))
          .map((a) => '${a['browser_download_url']}')
          .firstOrNull;
      if (downloadUrl != null) break;
    }
    return AppUpdate(
      version: version,
      notes: '${json['body'] ?? ''}'.trim(),
      pageUrl:
          '${json['html_url'] ?? 'https://github.com/$repository/releases'}',
      downloadUrl: downloadUrl,
    );
  }
}

/// Compares "X.Y.Z" versions numerically (missing or non-numeric parts count as 0); anything
/// after a "+" or "-" (build number, pre-release) is ignored.
int compareVersions(String a, String b) {
  List<int> parts(String v) => v
      .split(RegExp(r'[+-]'))
      .first
      .split('.')
      .map((p) => int.tryParse(p) ?? 0)
      .toList();
  final pa = parts(a), pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final x = i < pa.length ? pa[i] : 0, y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}
