/// Video link extraction for SSDM Android.
///
/// YouTube: uses the public InnerTube player API. The iOS client is tried
/// first because it returns an HLS manifest whose segments download without
/// the HTTP 403 byte budget that googlevideo direct URLs hit after ~24 MB;
/// adaptive direct-`url` formats are the fallback. Formats that require
/// signature deciphering (`signatureCipher`) are skipped on purpose, and
/// DRM/protected content is never touched.
/// Facebook: parses public page HTML for playable URLs (public videos only).
/// Generic fallback: direct .mp4/.m3u8 links found in a page's HTML.
///
/// Users are responsible for respecting sites' terms and copyright, and should
/// only download content they have the rights to.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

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

  /// For adaptive video-only formats paired with a separate audio stream:
  /// the audio URL to download and mux into the final MP4. Null when the
  /// format already contains audio (or is audio-only itself).
  final String? audioUrl;
  final int? audioSizeBytes;

  /// True when [url] (and [audioUrl], if any) is an HLS media playlist
  /// (.m3u8) whose MPEG-TS segments the engine downloads sequentially and
  /// muxes into MP4, instead of a direct media file URL.
  final bool isHls;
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
    this.audioUrl,
    this.audioSizeBytes,
    this.isHls = false,
  });
}

class VideoInfo {
  final String title;
  final String source; // YouTube / Facebook / Web
  final List<VideoFormat> formats;

  /// Video duration in seconds when known (YouTube lengthSeconds), else 0.
  /// Used to estimate format sizes (bitrate x duration) for the quality
  /// picker and the pre-download free-storage check.
  final int durationSeconds;

  /// Original page URL the formats came from. Kept so the download engine
  /// can re-fetch fresh media URLs when a googlevideo URL starts returning
  /// HTTP 403 after its per-URL byte budget is exhausted.
  final String pageUrl;

  /// Which extractor/client produced these formats (VISIONOS, IOS,
  /// ANDROID_VR, ANDROID, NewPipe, Facebook, Web). Shown on the download
  /// tile's diagnostic line so a failure screenshot names its source.
  final String extractor;
  const VideoInfo({
    required this.title,
    required this.source,
    required this.formats,
    this.pageUrl = '',
    this.durationSeconds = 0,
    this.extractor = '',
  });
}

/// Best-known size of [format] in bytes: the exact size when the source
/// provided one, else an estimate from bitrate x duration (HLS variant
/// BANDWIDTH already includes its paired audio rendition). Null when
/// neither is available.
int? estimateFormatBytes(VideoFormat format, int durationSeconds) {
  if (format.sizeBytes != null && format.sizeBytes! > 0) {
    return format.sizeBytes;
  }
  final bitrate = format.bitrate;
  if (bitrate != null && bitrate > 0 && durationSeconds > 0) {
    return (bitrate * durationSeconds / 8).round();
  }
  return null;
}

/// Quality ordering for video formats at (roughly) the same height:
/// higher frame rate first, then higher bitrate. Deduping by height on
/// bandwidth alone could keep a 1080p30 variant over a 1080p60 one
/// (a high-bitrate 30 fps encode can outrank 60 fps on BANDWIDTH),
/// silently halving the motion the user picked. Pure/testable.
int compareVideoQuality(VideoFormat a, VideoFormat b) {
  final fps = (b.fps ?? 0).compareTo(a.fps ?? 0);
  if (fps != 0) return fps;
  return (b.bitrate ?? 0).compareTo(a.bitrate ?? 0);
}

/// Pick the format matching a previously chosen quality from a freshly
/// fetched format list (used when refreshing an expired/403 media URL).
/// For video: same height if available (preferring the chosen [fps],
/// else the highest fps, then bitrate), else the closest height. For
/// audio-only: the highest-bitrate audio format. Null when none qualify.
VideoFormat? matchFormat(
  List<VideoFormat> formats, {
  int? height,
  int? fps,
  required bool audioOnly,
}) {
  if (audioOnly) {
    VideoFormat? best;
    for (final f in formats) {
      if (!f.audioOnly) continue;
      if (best == null || (f.bitrate ?? 0) > (best.bitrate ?? 0)) best = f;
    }
    return best;
  }
  final videos = formats.where((f) => !f.audioOnly).toList();
  if (videos.isEmpty) return null;
  if (height == null) return videos.first;
  // Same height: never downgrade fps on a URL refresh — prefer the
  // exact chosen fps, else the highest fps/bitrate at that height.
  final sameHeight = videos.where((f) => f.height == height).toList()
    ..sort(compareVideoQuality);
  if (sameHeight.isNotEmpty) {
    if (fps != null) {
      for (final f in sameHeight) {
        if (f.fps == fps) return f;
      }
    }
    return sameHeight.first;
  }
  VideoFormat? best;
  for (final f in videos) {
    if (f.height == null) continue;
    if (best == null ||
        (f.height! - height).abs() < (best.height! - height).abs() ||
        ((f.height! - height).abs() == (best.height! - height).abs() &&
            compareVideoQuality(f, best) < 0)) {
      best = f;
    }
  }
  return best ?? videos.first;
}

class VideoExtractException implements Exception {
  final String message;
  VideoExtractException(this.message);
  @override
  String toString() => message;
}

/// Ask the server for an uncompressed body on [req].
///
/// Dart's HttpClient only advertises `Accept-Encoding: gzip` (and only
/// auto-uncompresses) when autoUncompress is on. The download engine turns
/// it off for exact media byte counts, so its requests carried NO
/// Accept-Encoding at all — and with an Apple (VISIONOS/IOS) user agent,
/// googlevideo then answered HLS playlist requests with a compressed body
/// (brotli/gzip) that was fed straight into a UTF-8 decoder:
/// "FormatException: Unexpected extension byte (at offset 0)" at
/// playlist-audio, 0 B downloaded. Explicit `identity` on every request
/// (text and media alike) stops the server choosing an encoding Dart
/// cannot decode, and keeps Range/byte counts exact.
void applyIdentityEncoding(HttpClientRequest req) {
  req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
}

/// Decode a TEXT response body (HLS playlist, InnerTube JSON, HTML) from
/// raw [bytes], honouring [contentEncoding] and magic bytes in case a
/// server compresses despite the identity request above. Gzip (1f 8b)
/// and zlib/deflate bodies are decompressed; plain bodies are UTF-8
/// decoded tolerantly (malformed bytes become U+FFFD instead of throwing
/// FormatException and killing the download). Brotli cannot be decoded
/// by dart:io, so it fails with a named, diagnosable error rather than
/// garbage text. Pure/testable.
String decodeTextBody(List<int> bytes, {String? contentEncoding}) {
  final encoding = (contentEncoding ?? '').toLowerCase();
  var data = bytes;
  final isGzip = data.length >= 2 && data[0] == 0x1f && data[1] == 0x8b;
  if (isGzip || encoding.contains('gzip') || encoding.contains('x-gzip')) {
    try {
      data = gzip.decode(data);
    } catch (_) {
      // Header/magic said gzip but the body is truncated/corrupt (or was
      // already uncompressed upstream): fall through to tolerant
      // decoding so parsing fails on content, not on encoding.
    }
  } else if (encoding.contains('deflate') ||
      (data.length >= 2 &&
          data[0] == 0x78 &&
          (data[0] << 8 | data[1]) % 31 == 0)) {
    try {
      data = zlib.decode(data);
    } catch (_) {
      // As above: tolerant-decode fallback, never an encoding throw.
    }
  } else if (encoding.split(',').map((e) => e.trim()).contains('br')) {
    throw const FormatException(
      'Server sent brotli (br) encoding, which cannot be decoded; '
      'identity encoding was requested',
    );
  }
  var text = utf8.decode(data, allowMalformed: true);
  if (text.startsWith('\uFEFF')) text = text.substring(1);
  return text;
}

/// Read a whole TEXT response body through [decodeTextBody]. Use for
/// every playlist/JSON/HTML fetch; never `transform(utf8.decoder)` a
/// network body directly (compressed bytes throw FormatException).
Future<String> readTextBody(HttpClientResponse resp) async {
  final bytes = <int>[];
  await for (final chunk in resp) {
    bytes.addAll(chunk);
  }
  return decodeTextBody(
    bytes,
    contentEncoding: resp.headers.value(HttpHeaders.contentEncodingHeader),
  );
}

/// True when an extractor/playability error is YouTube's sign-in / bot
/// wall. Pure/testable; used to tell the user to (re-)log in instead of
/// showing a generic failure.
bool isLoginWallText(String? text) {
  if (text == null) return false;
  final t = text.toLowerCase();
  return t.contains('login_required') ||
      t.contains('sign in to confirm') ||
      t.contains('not a bot') ||
      t.contains('login required');
}

/// Bilingual action for a login wall. When cookies exist but YouTube
/// still walls the request, the saved session has expired/been rejected
/// and the user must log in again in the Browser tab.
String loginWallHint({required bool loggedIn}) => loggedIn
    ? ' Saved YouTube login did not clear it (session may be stale); '
        'login is optional. / সংরক্ষিত YouTube login-এও খোলেনি (session '
        'পুরোনো হতে পারে); login ঐচ্ছিক।'
    : ' Login is optional and may help, but is not required. / '
        'Login ঐচ্ছিক, সাহায্য করতে পারে, কিন্তু বাধ্যতামূলক নয়।';

/// Platform channel shared with the download engine / browser tab.
const ssdmSystemChannel = MethodChannel('ssdm/system');

/// The user's own YouTube session, captured from the in-app browser after
/// they log in there. Some videos are bot-walled for anonymous InnerTube
/// clients (VISIONOS LOGIN_REQUIRED, IOS returns no HLS manifest), so the
/// extractor sends these cookies + visitorData to act as the signed-in
/// user. Cookie values are never logged. Persistence is wired by
/// DownloadManager via [onChanged] (SharedPreferences keys ytCookies /
/// ytVisitorData).
class VideoSession {
  static String? youtubeCookies;
  static String? visitorData;

  /// Called whenever cookies/visitorData change so the app can persist.
  static void Function()? onChanged;

  static bool get isLoggedIn => isYouTubeLoggedInCookies(youtubeCookies);

  static void setCookies(String? cookies) {
    final value =
        (cookies == null || cookies.trim().isEmpty) ? null : cookies.trim();
    if (value == youtubeCookies) return;
    youtubeCookies = value;
    onChanged?.call();
  }

  static void setVisitorData(String? data) {
    final value = (data == null || data.trim().isEmpty) ? null : data.trim();
    if (value == visitorData) return;
    visitorData = value;
    onChanged?.call();
  }

  static void clear() {
    youtubeCookies = null;
    visitorData = null;
    onChanged?.call();
  }
}

/// True when a Cookie header string carries a signed-in YouTube session
/// (SAPISID / __Secure-3PAPISID are only set after login). Pure/testable.
bool isYouTubeLoggedInCookies(String? cookies) {
  if (cookies == null || cookies.isEmpty) return false;
  return cookies.contains('SAPISID=') || cookies.contains('__Secure-3PAPISID=');
}

/// Extract VISITOR_DATA from a YouTube page's ytcfg blob. Pure/testable.
String? parseVisitorData(String html) {
  final m = RegExp(r'"VISITOR_DATA"\s*:\s*"([^"]+)"').firstMatch(html) ??
      RegExp(r'"visitorData"\s*:\s*"([^"]+)"').firstMatch(html);
  final value = m?.group(1)?.trim();
  return (value == null || value.isEmpty) ? null : value;
}

String? _cookieValue(String cookies, String name) {
  for (final part in cookies.split(';')) {
    final eq = part.indexOf('=');
    if (eq > 0 && part.substring(0, eq).trim() == name) {
      return part.substring(eq + 1).trim();
    }
  }
  return null;
}

/// SAPISIDHASH Authorization header value for authenticated InnerTube
/// requests, or null when no SAPISID cookie is present.
String? sapisidHashHeader(String? cookies, {int? timestampSeconds}) {
  if (cookies == null) return null;
  final sapisid = _cookieValue(cookies, 'SAPISID') ??
      _cookieValue(cookies, '__Secure-3PAPISID');
  if (sapisid == null || sapisid.isEmpty) return null;
  final ts = timestampSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final digest = sha1.convert(
    utf8.encode('$ts $sapisid https://www.youtube.com'),
  );
  return 'SAPISIDHASH ${ts}_$digest';
}

/// Fetch + cache visitorData once (bot-wall requests fare better with a
/// stable visitor identity). Best-effort: failures leave it null.
Future<void> ensureVisitorData({
  Duration timeout = const Duration(seconds: 10),
}) async {
  if (VideoSession.visitorData != null) return;
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..userAgent = 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';
  try {
    final req = await client
        .getUrl(Uri.parse('https://www.youtube.com/'))
        .timeout(timeout);
    // Unauthenticated on purpose: the default flow must work without
    // login, and a stale session must not poison visitor identity.
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
    applyIdentityEncoding(req);
    final resp = await req.close().timeout(timeout);
    final body = await readTextBody(resp).timeout(timeout);
    if (resp.statusCode == 200) {
      VideoSession.setVisitorData(parseVisitorData(body));
    }
  } catch (_) {
    // Anonymous extraction may still work; never block on this.
  } finally {
    client.close(force: true);
  }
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

/// Hosts that reject parallel Range requests with HTTP 403 (verified live for
/// googlevideo.com: parallel segment ranges → first 206, rest 403, while
/// sequential range chunks work fine). Downloads from these hosts must use a
/// single segment fetched in sequential Range chunks.
bool needsSequentialChunks(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return host.contains('googlevideo.com') || host.contains('fbcdn');
}

bool isGoogleVideoUrl(String url) =>
    (Uri.tryParse(url)?.host.toLowerCase() ?? '').contains('googlevideo.com');

/// URL for one sequential chunk. googlevideo.com returns HTTP 403 for
/// Range-header chunks after ~16 MB (verified live), but accepts the range
/// as a `range=START-END` query parameter for chunk after chunk. Other hosts
/// (fbcdn) keep using the Range header, so their URL is returned unchanged.
String chunkUrlFor(String url, int start, int end) {
  if (!isGoogleVideoUrl(url)) return url;
  final sep = url.contains('?') ? '&' : '?';
  return '$url${sep}range=$start-$end';
}

// ---------------------------------------------------------------------------
// YouTube (InnerTube)
// ---------------------------------------------------------------------------

/// Parse an InnerTube player response. Pure function (testable).
VideoInfo parseYouTubePlayerResponse(
  Map<String, dynamic> json, {
  String pageUrl = '',
  String extractor = '',
}) {
  final details = json['videoDetails'] as Map<String, dynamic>?;
  final title = (details?['title'] as String?)?.trim();
  final durationSeconds =
      int.tryParse('${details?['lengthSeconds'] ?? ''}') ?? 0;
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
  // Collect raw formats first; pairing/dedup happens below. YouTube's
  // ANDROID client now returns NO progressive (video+audio) formats, only
  // adaptive video-only + audio-only streams, so video-only MP4 formats are
  // paired with the best audio stream and muxed after download.
  final rawFormats = <({VideoFormat format, String mime, bool progressive})>[];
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
      if (mime.contains('webm')) container = 'webm';
      if (mime.contains('mp4') && isAudio) container = 'm4a';
      final String label;
      if (isAudio) {
        final kbps =
            bitrate != null ? ' • ${(bitrate / 1000).round()} kbps' : '';
        label = 'Audio only$kbps • ${container.toUpperCase()}';
      } else {
        final q = qualityLabel ?? (height != null ? '${height}p' : 'Video');
        final f = (fps != null && fps > 30) ? '$fps' : '';
        // Progressive formats contain audio; adaptive video-only do not
        // (paired formats get a "with audio" label further below).
        // These direct googlevideo URLs 403 after ~32 MB, unlike HLS
        // segments, so warn in the label (e.g. 2160p only exists here).
        final audioNote = progressive ? '' : ' • no audio';
        label =
            '$q$f • ${container.toUpperCase()}$audioNote • may stop (no HLS)';
      }
      rawFormats.add((
        format: VideoFormat(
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
        mime: mime,
        progressive: progressive,
      ));
    }
  }

  addAll(streaming['formats'], progressive: true);
  addAll(streaming['adaptiveFormats'], progressive: false);

  if (rawFormats.isEmpty) {
    throw VideoExtractException(
      'No direct download formats were returned for this video. '
      'It may require sign-in or be protected.',
    );
  }

  // Best audio-only MP4/M4A stream (AAC muxes cleanly into MP4).
  VideoFormat? bestAudio;
  for (final r in rawFormats) {
    final f = r.format;
    if (!f.audioOnly || f.container != 'm4a') continue;
    if (bestAudio == null || (f.bitrate ?? 0) > (bestAudio.bitrate ?? 0)) {
      bestAudio = f;
    }
  }

  // Heights available as MP4 video, so duplicate WEBM entries can be hidden.
  final mp4Heights = <int>{
    for (final r in rawFormats)
      if (!r.format.audioOnly &&
          r.format.container == 'mp4' &&
          r.format.height != null)
        r.format.height!,
  };

  final formats = <VideoFormat>[];
  // Keep one entry per label; prefer AVC (avc1) MP4 over AV1/VP9-in-MP4
  // because Android MediaMuxer reliably muxes AVC+AAC, then higher bitrate.
  final byLabel = <String, ({VideoFormat format, String mime})>{};
  void offer(VideoFormat f, String mime) {
    final key = f.audioOnly ? 'audio:${f.container}' : f.label;
    final existing = byLabel[key];
    if (existing == null) {
      byLabel[key] = (format: f, mime: mime);
      return;
    }
    final newIsAvc = mime.contains('avc1');
    final oldIsAvc = existing.mime.contains('avc1');
    if ((newIsAvc && !oldIsAvc) ||
        (newIsAvc == oldIsAvc &&
            (f.bitrate ?? 0) > (existing.format.bitrate ?? 0))) {
      byLabel[key] = (format: f, mime: mime);
    }
  }

  for (final r in rawFormats) {
    final f = r.format;
    if (f.audioOnly) {
      // Offer only the best audio stream per container.
      offer(f, r.mime);
      continue;
    }
    if (f.container == 'webm' &&
        f.height != null &&
        mp4Heights.contains(f.height)) {
      continue; // MP4 at same height exists; avoid duplicate/confusion
    }
    if (!r.progressive && f.container == 'mp4' && bestAudio != null) {
      // Pair video-only MP4 with best audio; engine downloads both and
      // muxes them into one MP4 with sound.
      final q = f.label.split(' •').first;
      offer(
        VideoFormat(
          label: '$q • MP4 • with audio • may stop (no HLS)',
          url: f.url,
          height: f.height,
          fps: f.fps,
          bitrate: f.bitrate,
          sizeBytes: (f.sizeBytes != null && bestAudio.sizeBytes != null)
              ? f.sizeBytes! + bestAudio.sizeBytes!
              : f.sizeBytes,
          container: f.container,
          hasAudio: true,
          audioUrl: bestAudio.url,
          audioSizeBytes: bestAudio.sizeBytes,
        ),
        r.mime,
      );
    } else {
      offer(f, r.mime);
    }
  }
  formats.addAll(byLabel.values.map((e) => e.format));

  // Sort: video with audio first (by height desc), then video-only, then audio.
  formats.sort((a, b) {
    int rank(VideoFormat f) => f.audioOnly ? 2 : (f.hasAudio ? 0 : 1);
    final r = rank(a).compareTo(rank(b));
    if (r != 0) return r;
    final h = (b.height ?? 0).compareTo(a.height ?? 0);
    if (h != 0) return h;
    return compareVideoQuality(a, b);
  });
  return VideoInfo(
    title: (title == null || title.isEmpty) ? 'YouTube video' : title,
    source: 'YouTube',
    formats: formats,
    pageUrl: pageUrl,
    durationSeconds: durationSeconds,
    extractor: extractor,
  );
}

// ---------------------------------------------------------------------------
// YouTube HLS (iOS client hlsManifestUrl)
// ---------------------------------------------------------------------------

/// Parse an HLS attribute list (`BANDWIDTH=123,CODECS="avc1...,mp4a..."`).
/// Quoted values may contain commas. Pure function (testable).
Map<String, String> parseHlsAttributes(String s) {
  final attrs = <String, String>{};
  for (final m in RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)').allMatches(s)) {
    var value = m.group(2)!;
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    attrs[m.group(1)!] = value;
  }
  return attrs;
}

String _resolveHlsUrl(String url, String baseUrl) {
  if (url.startsWith('http://') || url.startsWith('https://')) return url;
  final base = Uri.tryParse(baseUrl);
  if (base == null) return url;
  return base.resolve(url).toString();
}

/// Parse a YouTube HLS master playlist into quality choices. Only AVC
/// (avc1) variants are kept because Android MediaMuxer reliably muxes
/// AVC+AAC TS segments into MP4; VP9/AV1 variants are dropped. Each variant
/// is paired with the audio rendition playlist of its AUDIO group, and the
/// best audio rendition is also offered as an audio-only choice. Returns
/// null when no usable variant exists. Pure function (testable).
VideoInfo? parseHlsMaster(
  String master, {
  required String title,
  required String pageUrl,
  String baseUrl = '',
  int durationSeconds = 0,
  String extractor = '',
}) {
  final lines = master.split('\n').map((l) => l.trim()).toList();
  // Audio renditions: GROUP-ID -> (playlist URI, quality score). EXT-X-MEDIA
  // usually has no BANDWIDTH; YouTube group ids are itags ("233"/"234"),
  // where the higher id is the higher-bitrate rendition.
  final audioByGroup = <String, ({String uri, int score})>{};
  for (final line in lines) {
    if (!line.startsWith('#EXT-X-MEDIA:')) continue;
    final attrs = parseHlsAttributes(line.substring('#EXT-X-MEDIA:'.length));
    if (attrs['TYPE'] != 'AUDIO') continue;
    final group = attrs['GROUP-ID'];
    final uri = attrs['URI'];
    if (group == null || uri == null || uri.isEmpty) continue;
    final score =
        int.tryParse(attrs['BANDWIDTH'] ?? '') ?? int.tryParse(group) ?? 0;
    final existing = audioByGroup[group];
    if (existing == null || score > existing.score) {
      audioByGroup[group] = (uri: _resolveHlsUrl(uri, baseUrl), score: score);
    }
  }

  // Variants, deduped by height keeping the highest fps, then bandwidth.
  final byHeight = <int, VideoFormat>{};
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
    final attrs = parseHlsAttributes(
      line.substring('#EXT-X-STREAM-INF:'.length),
    );
    // Variant playlist URL is the next non-empty, non-tag line.
    String? variantUrl;
    for (var j = i + 1; j < lines.length; j++) {
      if (lines[j].isEmpty) continue;
      if (!lines[j].startsWith('#')) variantUrl = lines[j];
      break;
    }
    if (variantUrl == null) continue;
    final codecs = attrs['CODECS'] ?? '';
    if (!codecs.contains('avc1')) continue; // VP9/AV1 cannot mux to MP4
    final res = RegExp(r'(\d+)x(\d+)').firstMatch(attrs['RESOLUTION'] ?? '');
    final height = res == null ? null : int.tryParse(res.group(2)!);
    if (height == null) continue;
    final bandwidth = int.tryParse(attrs['BANDWIDTH'] ?? '');
    final fps = double.tryParse(attrs['FRAME-RATE'] ?? '')?.round();
    final audioUri = audioByGroup[attrs['AUDIO']]?.uri;
    final fpsSuffix = (fps != null && fps > 30) ? '$fps' : '';
    final format = VideoFormat(
      label: audioUri != null
          ? '${height}p$fpsSuffix • MP4 • with audio'
          : '${height}p$fpsSuffix • MP4 • no audio',
      url: _resolveHlsUrl(variantUrl, baseUrl),
      height: height,
      fps: fps,
      bitrate: bandwidth,
      container: 'mp4',
      hasAudio: audioUri != null,
      audioUrl: audioUri,
      isHls: true,
    );
    final existing = byHeight[height];
    if (existing == null || compareVideoQuality(format, existing) < 0) {
      byHeight[height] = format;
    }
  }
  if (byHeight.isEmpty) return null;

  final formats = byHeight.values.toList()
    ..sort((a, b) {
      final h = (b.height ?? 0).compareTo(a.height ?? 0);
      return h != 0 ? h : compareVideoQuality(a, b);
    });
  // Audio-only choice from the best audio rendition.
  if (audioByGroup.isNotEmpty) {
    final best = audioByGroup.values.reduce(
      (a, b) => b.score > a.score ? b : a,
    );
    formats.add(
      VideoFormat(
        label: 'Audio only • M4A',
        url: best.uri,
        container: 'm4a',
        audioOnly: true,
        isHls: true,
      ),
    );
  }
  return VideoInfo(
    title: title.isEmpty ? 'YouTube video' : title,
    source: 'YouTube',
    formats: formats,
    pageUrl: pageUrl,
    durationSeconds: durationSeconds,
    extractor: extractor,
  );
}

/// Parse an HLS media playlist into segment URLs (in order), the total
/// duration in seconds (sum of #EXTINF) and a parallel list of HTTP
/// Range header values (null = whole resource). Relative segment URLs
/// are resolved against [baseUrl]. Pure function (testable).
///
/// #EXT-X-MAP init segments (fMP4) are included in sequence as a
/// segment of their own — ignoring them concatenates fragments without
/// their init segment and the extractor then reads only the first
/// fragment. #EXT-X-BYTERANGE segments carry their byte range so the
/// downloader fetches exactly that slice instead of the whole file
/// once per segment.
({List<String> urls, double durationSeconds, List<String?> ranges})
    parseHlsSegments(
  String playlist, {
  String baseUrl = '',
}) {
  final urls = <String>[];
  final ranges = <String?>[];
  var duration = 0.0;
  String? pendingRange;
  var nextRangeStart = 0;

  String? rangeHeader(String spec) {
    // "length[@offset]"; offset defaults to the end of the last range.
    final parts = spec.trim().split('@');
    final length = int.tryParse(parts.first);
    if (length == null || length <= 0) return null;
    final start = parts.length > 1
        ? (int.tryParse(parts[1]) ?? nextRangeStart)
        : nextRangeStart;
    nextRangeStart = start + length;
    return 'bytes=$start-${start + length - 1}';
  }

  for (final raw in playlist.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    if (line.startsWith('#EXT-X-MAP:')) {
      final attrs = parseHlsAttributes(line.substring('#EXT-X-MAP:'.length));
      final uri = attrs['URI'];
      if (uri != null && uri.isNotEmpty) {
        urls.add(_resolveHlsUrl(uri, baseUrl));
        ranges.add(
          attrs['BYTERANGE'] == null ? null : rangeHeader(attrs['BYTERANGE']!),
        );
      }
    } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
      pendingRange = rangeHeader(line.substring('#EXT-X-BYTERANGE:'.length));
    } else if (line.startsWith('#EXTINF:')) {
      final value = line.substring('#EXTINF:'.length).split(',').first;
      duration += double.tryParse(value) ?? 0;
    } else if (!line.startsWith('#')) {
      urls.add(_resolveHlsUrl(line, baseUrl));
      ranges.add(pendingRange);
      pendingRange = null;
    }
  }
  return (urls: urls, durationSeconds: duration, ranges: ranges);
}

/// InnerTube clients tried in order: VISIONOS first (returns an HLS
/// manifest without poToken and, unlike IOS, is not login-walled on some
/// networks), then IOS (also HLS; retried up to 3 times, see fetchYouTube),
/// then ANDROID_VR and ANDROID, checking
/// each response for an HLS manifest before using adaptive formats. YouTube periodically
/// rejects old client versions with HTTP 400, so several current clients
/// are kept.
const _youTubeClients = <Map<String, Object>>[
  {
    'name': '101',
    'userAgent': 'com.google.visionos.youtube/1.02 (RealityDevice14,1; U; CPU '
        'visionOS 2_0 like Mac OS X;)',
    'client': {
      'clientName': 'VISIONOS',
      'clientVersion': '1.02',
      'deviceModel': 'RealityDevice14,1',
      'osName': 'visionOS',
      'osVersion': '2.0',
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
    'userAgent': 'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; '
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
];

/// Fetch formats for [url]. With [budget] set (download-time URL refresh)
/// the whole extraction — visitorData, every InnerTube client attempt and
/// NewPipe — is time-boxed to that budget, so a refresh can never outlive
/// the download engine's 30 s zero-byte watchdog and hide its real error
/// behind a generic "no data" failure (v1.4.4). Without a budget (quality
/// picker) behaviour is unchanged, including NewPipe's 90 s allowance.
Future<VideoInfo> fetchYouTube(String url, {Duration? budget}) async {
  final id = extractYouTubeId(url);
  if (id == null) {
    throw VideoExtractException('Not a valid YouTube video link.');
  }
  final deadline = budget == null ? null : DateTime.now().add(budget);
  Duration? remaining() => deadline?.difference(DateTime.now());
  bool budgetSpent() {
    final r = remaining();
    return r != null && r <= const Duration(seconds: 2);
  }

  Duration attemptTimeout() {
    final r = remaining();
    if (r == null) return const Duration(seconds: 20);
    // Budget mode: no single request may eat the whole refresh budget;
    // every client (and NewPipe) must get a chance within it.
    const cap = Duration(seconds: 6);
    return r < cap ? r : cap;
  }

  await ensureVisitorData(
    timeout: budget == null
        ? const Duration(seconds: 10)
        : const Duration(seconds: 5),
  );
  Object? lastError;
  // Adaptive (direct-URL) result kept as fallback while other clients are
  // still tried for an HLS manifest, which downloads without the ~32 MB
  // googlevideo 403 cutoff. HLS AVC variants top out at 1080p, so higher
  // qualities (1440p/2160p) only exist as adaptive and may stop partway.
  VideoInfo? adaptiveFallback;
  // Unauthenticated FIRST, always: extraction must work without login,
  // and stale saved cookies can themselves trigger LOGIN_REQUIRED/403.
  // Only when no HLS was found unauthenticated do saved cookies get one
  // optional enhancement pass; its failure never replaces the
  // unauthenticated adaptive fallback.
  for (final useCookies in <bool>[
    false,
    if (VideoSession.isLoggedIn) true,
  ]) {
    for (final spec in _youTubeClients) {
      final clientContext = spec['client']! as Map<String, Object>;
      final isIos = clientContext['clientName'] == 'IOS';
      // IOS is the HLS source and can transiently fail (LOGIN_REQUIRED,
      // missing manifest, master fetch error), so retry it up to 3 attempts
      // with 1 s / 2 s backoff before falling to the other clients.
      final attempts = isIos ? 3 : 1;
      for (var attempt = 1; attempt <= attempts; attempt++) {
        if (budgetSpent()) break;
        if (attempt > 1) {
          await Future<void>.delayed(Duration(seconds: attempt - 1));
        }
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 20)
          ..userAgent = spec['userAgent']! as String;
        try {
          final req = await client
              .postUrl(
                Uri.parse(
                  'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
                ),
              )
              .timeout(attemptTimeout());
          applyIdentityEncoding(req);
          req.headers.contentType = ContentType.json;
          req.headers.set('X-YouTube-Client-Name', spec['name']! as String);
          req.headers.set(
            'X-YouTube-Client-Version',
            clientContext['clientVersion']! as String,
          );
          // Cookies only on the optional second pass (see above).
          final cookies = useCookies ? VideoSession.youtubeCookies : null;
          if (cookies != null) {
            req.headers.set('Cookie', cookies);
            final auth = sapisidHashHeader(cookies);
            if (auth != null) {
              req.headers.set('Authorization', auth);
              req.headers.set('X-Origin', 'https://www.youtube.com');
            }
          }
          final clientWithVisitor = <String, Object>{
            ...clientContext,
            if (VideoSession.visitorData != null)
              'visitorData': VideoSession.visitorData!,
          };
          req.write(
            jsonEncode({
              'videoId': id,
              'context': {'client': clientWithVisitor},
              'playbackContext': {
                'contentPlaybackContext': {
                  'html5Preference': 'HTML5_PREF_WANTS'
                },
              },
              'racyCheckOk': true,
              'contentCheckOk': true,
            }),
          );
          final resp = await req.close().timeout(attemptTimeout());
          final body = await readTextBody(resp).timeout(attemptTimeout());
          if (resp.statusCode != 200) {
            lastError = 'HTTP ${resp.statusCode}';
            continue; // retry IOS, or try the next client
          }
          final json = jsonDecode(body) as Map<String, dynamic>;
          // Prefer HLS: its segments download without the googlevideo
          // direct-URL HTTP 403 byte budget (~32 MB). Check every client's
          // response for a manifest, not just IOS.
          final streaming = json['streamingData'] as Map<String, dynamic>?;
          final hlsUrl = streaming?['hlsManifestUrl'] as String?;
          if (hlsUrl != null && hlsUrl.isNotEmpty) {
            try {
              final master = await _fetchHlsMaster(
                hlsUrl,
                spec['userAgent']! as String,
                timeout: attemptTimeout(),
                useCookies: useCookies,
              );
              final details = json['videoDetails'] as Map<String, dynamic>?;
              final info = parseHlsMaster(
                master,
                title: (details?['title'] as String?)?.trim() ?? '',
                pageUrl: url,
                baseUrl: hlsUrl,
                durationSeconds:
                    int.tryParse('${details?['lengthSeconds'] ?? ''}') ?? 0,
                extractor: clientContext['clientName']! as String,
              );
              if (info != null) return info;
            } catch (_) {
              // Master fetch/parse failed; IOS gets another attempt above,
              // other clients fall through to adaptive formats below.
            }
          }
          // No usable HLS from this response. Keep adaptive formats as
          // fallback, but keep trying (IOS retries, then other clients)
          // for an HLS manifest before giving up on it.
          try {
            adaptiveFallback ??= parseYouTubePlayerResponse(
              json,
              pageUrl: url,
              extractor: clientContext['clientName']! as String,
            );
          } on VideoExtractException catch (e) {
            lastError = e;
          }
        } on VideoExtractException catch (e) {
          // One client may be login-walled while another works (e.g. IOS
          // LOGIN_REQUIRED, ANDROID fine), so retry/try the next client and
          // only surface the error when every client has failed.
          lastError = e;
        } catch (e) {
          lastError = e;
        } finally {
          client.close(force: true);
        }
      }
    }
    // No HLS from any InnerTube client. Try NewPipeExtractor (native,
    // maintained extraction incl. cipher solving) before settling for the
    // adaptive direct URLs that 403 after ~8-32 MB.
  }
  final newPipeRemaining = remaining();
  var newPipe = (newPipeRemaining != null &&
          newPipeRemaining <= const Duration(seconds: 3))
      ? null
      : await _fetchViaNewPipe(
          url,
          timeout: newPipeRemaining ?? const Duration(seconds: 90),
          useCookies: false,
        );
  if (newPipe == null && VideoSession.isLoggedIn && !budgetSpent()) {
    final r = remaining();
    newPipe = await _fetchViaNewPipe(
      url,
      timeout: r ?? const Duration(seconds: 90),
      useCookies: true,
    );
  }
  if (newPipe != null) return newPipe;
  if (adaptiveFallback != null) return adaptiveFallback;
  if (budgetSpent()) {
    throw VideoExtractException(
      'YouTube refresh timed out'
      '${lastError == null ? '' : ' (last: $lastError)'}.'
      '${isLoginWallText('$lastError') ? loginWallHint(loggedIn: VideoSession.isLoggedIn) : ''}',
    );
  }
  final loginHint = isLoginWallText('$lastError')
      ? loginWallHint(loggedIn: VideoSession.isLoggedIn)
      : VideoSession.isLoggedIn
          ? ''
          : loginWallHint(loggedIn: false);
  if (lastError is VideoExtractException) {
    throw VideoExtractException('${lastError.message}$loginHint');
  }
  throw VideoExtractException(
    'YouTube request failed ($lastError). '
    'Please check your connection and try again.$loginHint',
  );
}

/// NewPipeExtractor fallback via the Android platform channel. Returns
/// null when the channel is unavailable (tests/desktop) or extraction
/// fails, so callers can fall back to InnerTube adaptive formats.
Future<VideoInfo?> _fetchViaNewPipe(
  String url, {
  Duration timeout = const Duration(seconds: 90),
  bool useCookies = false,
}) async {
  try {
    final result = await ssdmSystemChannel
        .invokeMapMethod<String, dynamic>('extractYouTube', {
      'url': url,
      'cookies': useCookies ? VideoSession.youtubeCookies : null,
    }).timeout(timeout);
    if (result == null) return null;
    // Prefer its HLS manifest when present (segment downloads, no 403
    // byte budget); otherwise map the adaptive streams.
    final hlsUrl = result['hlsUrl'] as String?;
    if (hlsUrl != null && hlsUrl.isNotEmpty) {
      try {
        final master = await _fetchHlsMaster(
          hlsUrl,
          'com.google.visionos.youtube/1.02 (RealityDevice14,1; U; CPU '
          'visionOS 2_0 like Mac OS X;)',
          timeout: timeout,
          useCookies: useCookies,
        );
        final info = parseHlsMaster(
          master,
          title: (result['title'] as String?)?.trim() ?? '',
          pageUrl: url,
          baseUrl: hlsUrl,
          durationSeconds: (result['duration'] as num?)?.toInt() ?? 0,
          extractor: 'NewPipe',
        );
        if (info != null) return info;
      } catch (_) {
        // Fall through to stream mapping below.
      }
    }
    return parseNewPipeResult(result, pageUrl: url);
  } catch (_) {
    return null;
  }
}

/// Map a NewPipeExtractor channel result to [VideoInfo]. Video-only
/// streams are paired with the best M4A audio for muxing; labels carry
/// the same 'may stop (no HLS)' warning as InnerTube adaptive formats.
/// Pure/testable; returns null when no usable stream is present.
VideoInfo? parseNewPipeResult(
  Map<String, dynamic> result, {
  required String pageUrl,
}) {
  List<Map<String, dynamic>> streamsOf(String key) =>
      ((result[key] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .where((e) => (e['url'] as String?)?.isNotEmpty ?? false)
          .toList();
  final audioStreams = streamsOf('audioStreams');
  Map<String, dynamic>? bestAudio;
  for (final a in audioStreams) {
    final format = '${a['format'] ?? ''}'.toUpperCase();
    final bitrate = (a['bitrate'] as num?)?.toInt() ?? 0;
    final bestBitrate = (bestAudio?['bitrate'] as num?)?.toInt() ?? -1;
    // Prefer M4A (muxes into MP4); among those, highest bitrate.
    final score = (format.contains('M4A') ? 1 << 30 : 0) + bitrate;
    final bestScore =
        ('${bestAudio?['format'] ?? ''}'.toUpperCase().contains('M4A')
                ? 1 << 30
                : 0) +
            bestBitrate;
    if (bestAudio == null || score > bestScore) bestAudio = a;
  }
  final formats = <VideoFormat>[];
  final seenHeights = <int>{};
  final videos = streamsOf('videoStreams')
    ..sort((a, b) {
      final h = ((b['height'] as num?)?.toInt() ?? 0)
          .compareTo((a['height'] as num?)?.toInt() ?? 0);
      if (h != 0) return h;
      final fps = ((b['fps'] as num?)?.toInt() ?? 0)
          .compareTo((a['fps'] as num?)?.toInt() ?? 0);
      if (fps != 0) return fps;
      return ((b['bitrate'] as num?)?.toInt() ?? 0)
          .compareTo((a['bitrate'] as num?)?.toInt() ?? 0);
    });
  for (final v in videos) {
    final height = (v['height'] as num?)?.toInt();
    if (height == null || height <= 0 || !seenHeights.add(height)) continue;
    final format = '${v['format'] ?? ''}'.toUpperCase();
    final container = format.contains('WEBM') ? 'webm' : 'mp4';
    final videoOnly = v['isVideoOnly'] == true;
    final fpsValue = (v['fps'] as num?)?.toInt();
    final fpsSuffix = (fpsValue != null && fpsValue > 30) ? '$fpsValue' : '';
    formats.add(
      VideoFormat(
        label: '${height}p$fpsSuffix • ${container.toUpperCase()}'
            '${videoOnly && bestAudio != null ? ' • with audio' : ''}'
            ' • may stop (no HLS)',
        url: v['url'] as String,
        height: height,
        fps: fpsValue,
        bitrate: (v['bitrate'] as num?)?.toInt(),
        container: container,
        hasAudio: !videoOnly || bestAudio != null,
        audioUrl: videoOnly ? (bestAudio?['url'] as String?) : null,
      ),
    );
  }
  if (bestAudio != null) {
    final bitrate = (bestAudio['bitrate'] as num?)?.toInt();
    formats.add(
      VideoFormat(
        label:
            'Audio only${bitrate != null && bitrate > 0 ? ' • ${(bitrate / 1000).round()} kbps' : ''} • M4A',
        url: bestAudio['url'] as String,
        bitrate: bitrate,
        container: 'm4a',
        audioOnly: true,
      ),
    );
  }
  if (formats.isEmpty) return null;
  final title = (result['title'] as String?)?.trim();
  return VideoInfo(
    title: (title == null || title.isEmpty) ? 'YouTube video' : title,
    source: 'YouTube',
    formats: formats,
    pageUrl: pageUrl,
    durationSeconds: (result['duration'] as num?)?.toInt() ?? 0,
    extractor: 'NewPipe',
  );
}

/// Fetch an HLS master playlist with the user agent of the client the
/// manifest was issued for (VISIONOS/IOS/...).
Future<String> _fetchHlsMaster(
  String url,
  String userAgent, {
  Duration timeout = const Duration(seconds: 20),
  bool useCookies = false,
}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = userAgent;
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
    applyIdentityEncoding(req);
    final cookies = useCookies ? VideoSession.youtubeCookies : null;
    if (cookies != null) req.headers.set('Cookie', cookies);
    final resp = await req.close().timeout(timeout);
    if (resp.statusCode != 200) {
      await resp
          .drain<void>()
          .timeout(const Duration(seconds: 10))
          .catchError((_) {});
      throw VideoExtractException(
        'HLS manifest request failed (HTTP ${resp.statusCode}).',
      );
    }
    return await readTextBody(resp).timeout(timeout);
  } finally {
    client.close(force: true);
  }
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
    final req = await client
        .getUrl(Uri.parse(url))
        .timeout(const Duration(seconds: 20));
    req.headers.set(HttpHeaders.acceptLanguageHeader, 'en-US,en;q=0.9');
    req.headers.set(
      HttpHeaders.acceptHeader,
      'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    );
    applyIdentityEncoding(req);
    final resp = await req.close().timeout(const Duration(seconds: 20));
    if (resp.statusCode >= 400) {
      throw VideoExtractException(
        'Page request failed (HTTP ${resp.statusCode}).',
      );
    }
    return await readTextBody(resp).timeout(const Duration(seconds: 20));
  } on VideoExtractException {
    rethrow;
  } catch (e) {
    throw VideoExtractException('Could not load the page: $e');
  } finally {
    client.close(force: true);
  }
}

/// URL variants tried for a Facebook link: original, then the mobile and
/// basic hosts (sometimes less aggressively blocked than www).
List<String> facebookUrlVariants(String url) {
  final variants = <String>[url];
  final uri = Uri.tryParse(url);
  if (uri != null && uri.host.toLowerCase().endsWith('facebook.com')) {
    for (final host in ['m.facebook.com', 'mbasic.facebook.com']) {
      final variant = uri.replace(host: host).toString();
      if (!variants.contains(variant)) variants.add(variant);
    }
  }
  return variants;
}

Future<VideoInfo> fetchFacebook(String url) async {
  // Facebook blocks unauthenticated scraping (share links return HTTP 400),
  // so try each host variant, then guide the user to the logged-in browser.
  for (final variant in facebookUrlVariants(url)) {
    try {
      final html = await _fetchHtml(variant);
      var formats = parseFacebookHtml(html);
      if (formats.isEmpty) formats = parseGenericHtml(html);
      if (formats.isNotEmpty) {
        return VideoInfo(
          title: _pageTitle(html, 'Facebook video'),
          source: 'Facebook',
          formats: formats,
          pageUrl: url,
          extractor: 'Facebook',
        );
      }
    } catch (_) {
      // Try the next variant.
    }
  }
  throw VideoExtractException(
    'Facebook blocked direct fetching (login required). Open the Browser '
    'tab, log in to Facebook, play the video and tap the download button. / '
    'Facebook সরাসরি আনতে দিচ্ছে না (লগইন লাগবে)। Browser ট্যাবে '
    'Facebook-এ লগইন করে ভিডিও চালিয়ে download বাটনে চাপ দিন।',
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
    pageUrl: url,
    extractor: 'Web',
  );
}

/// Entry point used by the Add flow.
Future<VideoInfo> fetchVideoInfo(String url) {
  if (isYouTubeUrl(url)) return fetchYouTube(url);
  if (isFacebookUrl(url)) return fetchFacebook(url);
  return fetchGenericPage(url);
}
