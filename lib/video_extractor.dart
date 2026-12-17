/// Video link extraction for SSDM Android.
///
/// YouTube: uses the public InnerTube player API and only formats that carry a
/// direct `url`. Formats that require signature deciphering (`signatureCipher`)
/// are skipped on purpose, and DRM/protected content is never touched.
/// Facebook: parses public page HTML for playable URLs (public videos only).
/// Generic fallback: direct .mp4/.m3u8 links found in a page's HTML.
///
/// Users are responsible for respecting sites' terms and copyright, and should
/// only download content they have the rights to.
library;

import 'dart:convert';
import 'dart:io';

class VideoFormat {
  final String label; // e.g. "720p • MP4" or "Audio only • M4A"
  final String url;
  final int? height;
  final int? fps;
  final int? bitrate;
  final int? sizeBytes;
  final String container; // mp4, webm, m4a...
  final bool audioOnly;
  final bool hasAudio;
  const VideoFormat({
    required this.label,
    required this.url,
    this.height,
    this.fps,
    this.bitrate,
    this.sizeBytes,
    required this.container,
    this.audioOnly = false,
    this.hasAudio = true,
  });
}

class VideoInfo {
  final String title;
  final String source; // YouTube / Facebook / Web
  final List<VideoFormat> formats;
  const VideoInfo({
    required this.title,
    required this.source,
    required this.formats,
  });
}

class VideoExtractException implements Exception {
  final String message;
  VideoExtractException(this.message);
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// URL detection
// ---------------------------------------------------------------------------

String? extractYouTubeId(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null) return null;
  final host = uri.host.toLowerCase().replaceFirst('www.', '');
  final idPattern = RegExp(r'^[A-Za-z0-9_-]{6,}$');
  if (host == 'youtu.be') {
    if (uri.pathSegments.isNotEmpty &&
        idPattern.hasMatch(uri.pathSegments.first)) {
      return uri.pathSegments.first;
    }
    return null;
  }
  if (host == 'youtube.com' ||
      host == 'm.youtube.com' ||
      host == 'music.youtube.com' ||
      host == 'youtube-nocookie.com') {
    final v = uri.queryParameters['v'];
    if (v != null && idPattern.hasMatch(v)) return v;
    final seg = uri.pathSegments;
    if (seg.length >= 2 &&
        (seg[0] == 'shorts' ||
            seg[0] == 'live' ||
            seg[0] == 'embed' ||
            seg[0] == 'v') &&
        idPattern.hasMatch(seg[1])) {
      return seg[1];
    }
  }
  return null;
}

bool isYouTubeUrl(String input) => extractYouTubeId(input) != null;

bool isFacebookUrl(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  if (host == 'fb.watch' || host.endsWith('.fb.watch')) return true;
  if (host == 'facebook.com' ||
      host.endsWith('.facebook.com') ||
      host == 'fb.com' ||
      host.endsWith('.fb.com')) {
    final p = uri.path.toLowerCase();
    return p.contains('/videos') ||
        p.contains('/watch') ||
        p.contains('/reel') ||
        p.contains('/share/v') ||
        p.contains('/share/r') ||
        uri.queryParameters.containsKey('v');
  }
  return false;
}

bool isVideoPageUrl(String input) =>
    isYouTubeUrl(input) || isFacebookUrl(input);

// ---------------------------------------------------------------------------
// YouTube (InnerTube)
// ---------------------------------------------------------------------------

/// Parse an InnerTube player response. Pure function (testable).
VideoInfo parseYouTubePlayerResponse(Map<String, dynamic> json) {
  final details = json['videoDetails'] as Map<String, dynamic>?;
  final title = (details?['title'] as String?)?.trim();
  final playability = json['playabilityStatus'] as Map<String, dynamic>?;
  final status = playability?['status'] as String?;
  final streaming = json['streamingData'] as Map<String, dynamic>?;
  if (streaming == null) {
    final reason = (playability?['reason'] as String?) ?? status ?? 'unknown';
    throw VideoExtractException(
      'YouTube did not return downloadable formats ($reason). '
      'The video may be private, age-restricted, live, or protected.',
    );
  }
  final formats = <VideoFormat>[];
  void addAll(dynamic list, {required bool progressive}) {
    if (list is! List) return;
    for (final raw in list) {
      if (raw is! Map<String, dynamic>) continue;
      final url = raw['url'] as String?;
      if (url == null || url.isEmpty) continue; // skip signatureCipher formats
      final mime = (raw['mimeType'] as String?) ?? '';
      final isAudio = mime.startsWith('audio/');
      final height = (raw['height'] as num?)?.toInt();
      final fps = (raw['fps'] as num?)?.toInt();
      final bitrate = (raw['bitrate'] as num?)?.toInt();
      final size = int.tryParse('${raw['contentLength'] ?? ''}');
      final qualityLabel = raw['qualityLabel'] as String?;
      var container = 'mp4';
      if (mime.contains('webm')) container = isAudio ? 'webm' : 'webm';
      if (mime.contains('mp4') && isAudio) container = 'm4a';
      final String label;
      if (isAudio) {
        final kbps = bitrate != null
            ? ' • ${(bitrate / 1000).round()} kbps'
            : '';
        label = 'Audio only$kbps • ${container.toUpperCase()}';
      } else {
        final q = qualityLabel ?? (height != null ? '${height}p' : 'Video');
        final f = (fps != null && fps > 30) ? '$fps' : '';
        // Progressive formats contain audio; adaptive video-only do not.
        final audioNote = progressive ? '' : ' • no audio';
        label = '$q$f • ${container.toUpperCase()}$audioNote';
      }
      formats.add(
        VideoFormat(
          label: label,
          url: url,
          height: height,
          fps: fps,
          bitrate: bitrate,
          sizeBytes: size,
          container: container,
          audioOnly: isAudio,
          hasAudio: progressive || isAudio,
        ),
      );
    }
  }

  addAll(streaming['formats'], progressive: true);
  addAll(streaming['adaptiveFormats'], progressive: false);

  if (formats.isEmpty) {
    throw VideoExtractException(
      'No direct download formats were returned for this video. '
      'It may require sign-in or be protected.',
    );
  }
  // Sort: video with audio first (by height desc), then video-only, then audio.
  formats.sort((a, b) {
    int rank(VideoFormat f) => f.audioOnly ? 2 : (f.hasAudio ? 0 : 1);
    final r = rank(a).compareTo(rank(b));
    if (r != 0) return r;
    return (b.height ?? 0).compareTo(a.height ?? 0);
  });
  return VideoInfo(
    title: (title == null || title.isEmpty) ? 'YouTube video' : title,
    source: 'YouTube',
    formats: formats,
  );
}

/// InnerTube clients tried in order. YouTube periodically rejects old client
/// versions with HTTP 400, so several current clients are kept as fallbacks.
const _youTubeClients = <Map<String, Object>>[
  {
    'name': '3',
    'userAgent':
        'com.google.android.youtube/20.10.38 (Linux; U; Android 15) gzip',
    'client': {
      'clientName': 'ANDROID',
      'clientVersion': '20.10.38',
      'androidSdkVersion': 35,
      'osName': 'Android',
      'osVersion': '15',
      'platform': 'MOBILE',
      'hl': 'en',
      'gl': 'US',
    },
  },
  {
    'name': '5',
    'userAgent':
        'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 '
        'like Mac OS X;)',
    'client': {
      'clientName': 'IOS',
      'clientVersion': '20.10.4',
      'deviceModel': 'iPhone16,2',
      'osName': 'iOS',
      'osVersion': '18.3.2.22D82',
      'platform': 'MOBILE',
      'hl': 'en',
      'gl': 'US',
    },
  },
  {
    'name': '28',
    'userAgent':
        'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; '
        'Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    'client': {
      'clientName': 'ANDROID_VR',
      'clientVersion': '1.65.10',
      'androidSdkVersion': 32,
      'deviceMake': 'Oculus',
      'deviceModel': 'Quest 3',
      'osName': 'Android',
      'osVersion': '12L',
      'platform': 'MOBILE',
      'hl': 'en',
      'gl': 'US',
    },
  },
];

Future<VideoInfo> fetchYouTube(String url) async {
  final id = extractYouTubeId(url);
  if (id == null) {
    throw VideoExtractException('Not a valid YouTube video link.');
  }
  Object? lastError;
  for (final spec in _youTubeClients) {
    final clientContext = spec['client']! as Map<String, Object>;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = spec['userAgent']! as String;
    try {
      final req = await client.postUrl(
        Uri.parse(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
        ),
      );
      req.headers.contentType = ContentType.json;
      req.headers.set('X-YouTube-Client-Name', spec['name']! as String);
      req.headers.set(
        'X-YouTube-Client-Version',
        clientContext['clientVersion']! as String,
      );
      req.write(
        jsonEncode({
          'videoId': id,
          'context': {'client': clientContext},
          'playbackContext': {
            'contentPlaybackContext': {'html5Preference': 'HTML5_PREF_WANTS'},
          },
          'racyCheckOk': true,
          'contentCheckOk': true,
        }),
      );
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();
      if (resp.statusCode != 200) {
        lastError = 'HTTP ${resp.statusCode}';
        continue; // try the next client
      }
      final json = jsonDecode(body) as Map<String, dynamic>;
      return parseYouTubePlayerResponse(json);
    } on VideoExtractException {
      rethrow; // playability/protected errors are final, not client issues
    } catch (e) {
      lastError = e;
    } finally {
      client.close(force: true);
    }
  }
  throw VideoExtractException(
    'YouTube request failed ($lastError). '
    'Please check your connection and try again.',
  );
}

// ---------------------------------------------------------------------------
// Facebook + generic page parsing
// ---------------------------------------------------------------------------

String _unescapeFbUrl(String s) {
  var out = s
      .replaceAll(r'\/', '/')
      .replaceAll(r'\u0025', '%')
      .replaceAll(r'\u0026', '&')
      .replaceAll(r'\u003d', '=')
      .replaceAll(r'\u003D', '=')
      .replaceAll('&amp;', '&');
  // Decode remaining \uXXXX escapes.
  out = out.replaceAllMapped(RegExp(r'\\u([0-9a-fA-F]{4})'), (m) {
    final code = int.tryParse(m.group(1)!, radix: 16);
    return code == null ? m.group(0)! : String.fromCharCode(code);
  });
  return out;
}

/// Parse Facebook page HTML for playable URLs. Pure function (testable).
List<VideoFormat> parseFacebookHtml(String html) {
  final found = <String, String>{}; // label -> url
  const keys = <String, String>{
    'playable_url_quality_hd': 'HD',
    'browser_native_hd_url': 'HD',
    'hd_src': 'HD',
    'playable_url': 'SD',
    'browser_native_sd_url': 'SD',
    'sd_src': 'SD',
  };
  keys.forEach((key, label) {
    final re = RegExp('"$key"\\s*:\\s*"([^"]+)"');
    for (final m in re.allMatches(html)) {
      final url = _unescapeFbUrl(m.group(1)!);
      if (url.startsWith('http')) found.putIfAbsent(label, () => url);
    }
  });
  final formats = <VideoFormat>[];
  if (found.containsKey('HD')) {
    formats.add(
      VideoFormat(
        label: 'HD • MP4',
        url: found['HD']!,
        container: 'mp4',
        height: 720,
      ),
    );
  }
  if (found.containsKey('SD') && found['SD'] != found['HD']) {
    formats.add(
      VideoFormat(
        label: 'SD • MP4',
        url: found['SD']!,
        container: 'mp4',
        height: 360,
      ),
    );
  }
  return formats;
}

/// Generic fallback: direct .mp4 / .m3u8 links inside page HTML.
List<VideoFormat> parseGenericHtml(String html) {
  final seen = <String>{};
  final formats = <VideoFormat>[];
  final re = RegExp(
    r'''https?:[^"'\s<>\\]+?\.(mp4|m3u8)(\?[^"'\s<>\\]*)?''',
    caseSensitive: false,
  );
  for (final m in re.allMatches(html)) {
    final url = _unescapeFbUrl(m.group(0)!);
    if (!seen.add(url)) continue;
    final ext = m.group(1)!.toLowerCase();
    formats.add(
      VideoFormat(
        label: 'Video • ${ext.toUpperCase()}',
        url: url,
        container: ext,
      ),
    );
    if (formats.length >= 10) break;
  }
  return formats;
}

String _pageTitle(String html, String fallback) {
  final og = RegExp(r'<meta[^>]+property="og:title"[^>]+content="([^"]+)"')
      .firstMatch(html);
  if (og != null && og.group(1)!.trim().isNotEmpty) {
    return _unescapeFbUrl(og.group(1)!).trim();
  }
  final t = RegExp(r'<title[^>]*>([^<]+)</title>').firstMatch(html);
  if (t != null && t.group(1)!.trim().isNotEmpty) return t.group(1)!.trim();
  return fallback;
}

Future<String> _fetchHtml(String url) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Safari/537.36';
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
    final resp = await req.close();
    if (resp.statusCode >= 400) {
      throw VideoExtractException(
        'Page request failed (HTTP ${resp.statusCode}).',
      );
    }
    return await resp.transform(utf8.decoder).join();
  } on VideoExtractException {
    rethrow;
  } catch (e) {
    throw VideoExtractException('Could not load the page: $e');
  } finally {
    client.close(force: true);
  }
}

Future<VideoInfo> fetchFacebook(String url) async {
  final html = await _fetchHtml(url);
  var formats = parseFacebookHtml(html);
  if (formats.isEmpty) formats = parseGenericHtml(html);
  if (formats.isEmpty) {
    throw VideoExtractException(
      'No downloadable video found. The video may be private, '
      'login-only, or Facebook changed its page layout.',
    );
  }
  return VideoInfo(
    title: _pageTitle(html, 'Facebook video'),
    source: 'Facebook',
    formats: formats,
  );
}

Future<VideoInfo> fetchGenericPage(String url) async {
  final html = await _fetchHtml(url);
  final formats = parseGenericHtml(html);
  if (formats.isEmpty) {
    throw VideoExtractException(
      'No direct video (.mp4/.m3u8) links found on this page.',
    );
  }
  return VideoInfo(
    title: _pageTitle(html, 'Web video'),
    source: 'Web',
    formats: formats,
  );
}

/// Entry point used by the Add flow.
Future<VideoInfo> fetchVideoInfo(String url) {
  if (isYouTubeUrl(url)) return fetchYouTube(url);
  if (isFacebookUrl(url)) return fetchFacebook(url);
  return fetchGenericPage(url);
}
