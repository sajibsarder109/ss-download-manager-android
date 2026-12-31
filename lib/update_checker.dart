/// In-app update check against the public GitHub releases of
/// sajibsarder109/ss-download-manager-android. No login/token needed.
/// Pure version/asset helpers are unit-tested; network + install live
/// in main.dart's dialog flow.
library;

import 'dart:convert';
import 'dart:io';

/// Keep in sync with pubspec.yaml version (without +build).
const String kAppVersion = '1.5.12';

const String kUpdateRepo = 'sajibsarder109/ss-download-manager-android';

/// Parse 'v1.5.1' / '1.5.1+21' / '1.5' into [major, minor, patch].
/// Returns null when unparseable.
List<int>? parseVersion(String raw) {
  var s = raw.trim();
  if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
  s = s.split('+').first.split('-').first;
  final parts = s.split('.');
  if (parts.isEmpty || parts.length > 3) return null;
  final out = <int>[];
  for (final p in parts) {
    final n = int.tryParse(p);
    if (n == null || n < 0) return null;
    out.add(n);
  }
  while (out.length < 3) {
    out.add(0);
  }
  return out;
}

/// -1 / 0 / 1 comparing dotted versions; unparseable counts as older.
int compareVersions(String a, String b) {
  final pa = parseVersion(a) ?? const [0, 0, 0];
  final pb = parseVersion(b) ?? const [0, 0, 0];
  for (var i = 0; i < 3; i++) {
    if (pa[i] != pb[i]) return pa[i] < pb[i] ? -1 : 1;
  }
  return 0;
}

bool isNewerVersion(String latest, String current) =>
    compareVersions(latest, current) > 0;

class UpdateAsset {
  final String name;
  final String downloadUrl;
  final int sizeBytes;
  const UpdateAsset(this.name, this.downloadUrl, this.sizeBytes);
}

class UpdateInfo {
  final String version; // e.g. 1.5.1 (no v)
  final String tag; // e.g. v1.5.1
  final String notes;
  final List<UpdateAsset> assets;
  const UpdateInfo({
    required this.version,
    required this.tag,
    required this.notes,
    required this.assets,
  });
}

/// Pick the APK asset for the device's preferred ABI order
/// (Build.SUPPORTED_ABIS, e.g. [arm64-v8a, armeabi-v7a, armeabi]).
/// New naming SSDM-v<version>-<abi>.apk first, legacy
/// app-<abi>-release.apk as fallback for old releases.
UpdateAsset? pickApkAsset(
  List<UpdateAsset> assets, {
  required String version,
  required List<String> supportedAbis,
}) {
  for (final abi in supportedAbis) {
    for (final name in ['SSDM-v$version-$abi.apk', 'app-$abi-release.apk']) {
      for (final a in assets) {
        if (a.name == name) return a;
      }
    }
  }
  // Last resort: any SSDM-*.apk (universal/future naming), never source.
  for (final a in assets) {
    if (a.name.startsWith('SSDM-') && a.name.endsWith('.apk')) return a;
  }
  return null;
}

/// Parse a GitHub "latest release" API JSON body. Null on bad shape.
UpdateInfo? parseLatestRelease(String body) {
  try {
    final j = jsonDecode(body);
    if (j is! Map) return null;
    final tag = (j['tag_name'] as String?)?.trim() ?? '';
    if (parseVersion(tag) == null) return null;
    final version = tag.startsWith('v') ? tag.substring(1) : tag;
    final assets = <UpdateAsset>[];
    final rawAssets = j['assets'];
    if (rawAssets is List) {
      for (final a in rawAssets) {
        if (a is Map) {
          final name = a['name'] as String?;
          final url = a['browser_download_url'] as String?;
          if (name != null && url != null) {
            assets.add(
              UpdateAsset(name, url, (a['size'] as num?)?.toInt() ?? 0),
            );
          }
        }
      }
    }
    return UpdateInfo(
      version: version,
      tag: tag,
      notes: (j['body'] as String?)?.trim() ?? '',
      assets: assets,
    );
  } catch (_) {
    return null;
  }
}

/// Fetch the latest release. Throws on network/HTTP failure so the
/// caller can stay silent (auto check) or show a message (manual).
Future<UpdateInfo> fetchLatestRelease({
  Duration timeout = const Duration(seconds: 15),
}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final req = await client
        .getUrl(
          Uri.parse(
              'https://api.github.com/repos/$kUpdateRepo/releases/latest'),
        )
        .timeout(timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
    req.headers.set(HttpHeaders.userAgentHeader, 'SSDM/$kAppVersion (Android)');
    final resp = await req.close().timeout(timeout);
    final body = await resp.transform(utf8.decoder).join().timeout(timeout);
    if (resp.statusCode != 200) {
      throw HttpException('GitHub HTTP ${resp.statusCode}');
    }
    final info = parseLatestRelease(body);
    if (info == null) throw const HttpException('Bad release data');
    return info;
  } finally {
    client.close(force: true);
  }
}

/// Download [asset] to [destPath] with progress (0..1, -1 unknown).
/// Writes via .tmp + rename so a partial APK is never installed.
Future<void> downloadUpdateApk(
  UpdateAsset asset,
  String destPath, {
  void Function(double progress)? onProgress,
}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    ..autoUncompress = false;
  final tmp = File('$destPath.tmp');
  try {
    final req = await client
        .getUrl(Uri.parse(asset.downloadUrl))
        .timeout(const Duration(seconds: 30));
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    req.headers.set(HttpHeaders.userAgentHeader, 'SSDM/$kAppVersion (Android)');
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200) {
      await resp.drain<void>().catchError((_) {});
      throw HttpException('HTTP ${resp.statusCode}');
    }
    final total = resp.contentLength > 0 ? resp.contentLength : asset.sizeBytes;
    var written = 0;
    final sink = tmp.openWrite();
    try {
      await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
        sink.add(chunk);
        written += chunk.length;
        onProgress?.call(total > 0 ? written / total : -1);
      }
    } finally {
      await sink.close();
    }
    if (written <= 0) throw const HttpException('Empty APK download');
    final dest = File(destPath);
    if (await dest.exists()) await dest.delete();
    await tmp.rename(destPath);
  } catch (_) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {}
    rethrow;
  } finally {
    client.close(force: true);
  }
}


/// Update popup snooze rule (Sajib, 2026-12-31): tapping "Later"
/// hides the popup for 3 days, tapping the cross (✕) for 7 days.
/// A newer release than the snoozed one shows again immediately.
/// Manual "Check for updates" always shows, ignoring the snooze.
int updateSnoozeDays(String action) => action == 'cross' ? 7 : 3;

bool shouldShowUpdatePopup({
  required int nowMs,
  required int snoozeUntilMs,
  required String snoozedVersion,
  required String latestVersion,
}) {
  if (nowMs >= snoozeUntilMs) return true;
  return isNewerVersion(latestVersion, snoozedVersion);
}
