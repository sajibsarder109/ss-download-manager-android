/// SS Download Manager (SSDM) for Android.
/// Free, original-code, IDM-style download manager.
/// Multi-connection segmented downloads, pause/resume, queue, batch download,
/// categories, speed limiter, share-intent capture, and YouTube/Facebook
/// video-link fetching with quality selection.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show ImageFilter;

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'update_checker.dart';
import 'video_extractor.dart';

// ---------------------------------------------------------------------------
// Helpers (pure, testable)
// ---------------------------------------------------------------------------

String formatBytes(num bytes) {
  if (bytes < 0) return '?';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${units[i]}';
}

String formatSpeed(num bps) => '${formatBytes(bps)}/s';

String formatEta(int remainingBytes, double bps) {
  if (bps <= 0 || remainingBytes <= 0) return '--:--';
  final secs = (remainingBytes / bps).ceil();
  final h = secs ~/ 3600;
  final m = (secs % 3600) ~/ 60;
  final s = secs % 60;
  if (h > 0) return '${h}h ${m}m';
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

/// Free bytes that must be available before (re)starting a download of
/// [totalBytes] (exact or estimated final size). When video+audio are
/// downloaded as separate parts and then muxed, the parts and the muxed
/// output coexist briefly, so ~2.2x the final size must be free (a 6 GB
/// video needs ~13 GB). Bytes already on disk count towards the parts, so
/// they are subtracted. Returns 0 when the size is unknown (check skipped).
int neededFreeBytes({
  required int totalBytes,
  required bool muxing,
  required int alreadyDownloaded,
}) {
  if (totalBytes <= 0) return 0;
  final needed = muxing ? (totalBytes * 2.2).ceil() : totalBytes;
  final remaining = needed - alreadyDownloaded;
  return remaining > 0 ? remaining : 0;
}

/// Length of [file], or 0 when it does not exist / cannot be stat'ed.
/// File.length() throws PathNotFoundException on a missing file, which
/// must never fail a download that already reached 100%.
Future<int> safeFileLength(File file) async {
  try {
    return await file.exists() ? await file.length() : 0;
  } catch (_) {
    return 0;
  }
}

/// Bytes to record for a completed item: the actual final file size when
/// it exists, otherwise the known downloaded total.
int chooseFinalBytes({required int actualBytes, required int knownBytes}) =>
    actualBytes > 0 ? actualBytes : knownBytes;

/// AAC sample rates by sampling-frequency index (ISO/IEC 14496-3).
const aacSampleRates = [
  96000,
  88200,
  64000,
  48000,
  44100,
  32000,
  24000,
  22050,
  16000,
  12000,
  11025,
  8000,
  7350,
];

/// 2-byte AudioSpecificConfig for AAC (default LC, object type 2), the
/// csd-0 an MP4 audio track needs. Null for an unsupported sample rate.
/// Mirrored in MainActivity.kt (cleanAudioFormat); tested here because
/// the Kotlin side cannot run under flutter test. E.g. 48 kHz stereo LC
/// is 0x1190 and 44.1 kHz stereo LC is 0x1210.
List<int>? aacAudioSpecificConfig({
  required int sampleRate,
  required int channels,
  int profile = 2,
}) {
  final index = aacSampleRates.indexOf(sampleRate);
  if (index < 0 || channels < 1 || channels > 7) return null;
  return [
    (profile << 3) | (index >> 1),
    ((index & 1) << 7) | (channels << 3),
  ];
}

/// One ADTS frame inside a sample: byte [offset], [headerSize] (7, or 9
/// with CRC) and total [frameLength] including the header.
typedef AdtsFrame = ({int offset, int headerSize, int frameLength});

/// Parse [bytes] as a chain of ADTS frames that EXACTLY covers the whole
/// sample, or return null when it is not ADTS-framed. Separate HLS audio
/// renditions are often raw ADTS (.aac segments) and Android's extractor
/// can hand the muxer samples still carrying ADTS headers (is-adts=1);
/// writing those verbatim into MP4, whose AAC samples must be raw access
/// units, yields a track players cannot decode — Completed, but silent
/// (v1.4.6). Exact-cover parsing makes a false positive on raw AAC
/// negligible. Mirrored in MainActivity.kt (adtsFrameChain).
List<AdtsFrame>? adtsFrameChain(List<int> bytes) {
  if (bytes.length < 7) return null;
  final frames = <AdtsFrame>[];
  var offset = 0;
  while (offset < bytes.length) {
    if (offset + 7 > bytes.length) return null;
    // Syncword 0xFFF, layer bits always 0.
    if (bytes[offset] != 0xFF || (bytes[offset + 1] & 0xF6) != 0xF0) {
      return null;
    }
    final protectionAbsent = bytes[offset + 1] & 0x01;
    final headerSize = protectionAbsent == 1 ? 7 : 9;
    final frameLength = ((bytes[offset + 3] & 0x03) << 11) |
        (bytes[offset + 4] << 3) |
        (bytes[offset + 5] >> 5);
    if (frameLength <= headerSize || offset + frameLength > bytes.length) {
      return null;
    }
    frames.add((
      offset: offset,
      headerSize: headerSize,
      frameLength: frameLength,
    ));
    offset += frameLength;
  }
  return frames.isEmpty ? null : frames;
}

/// Length in bytes of an ID3v2 tag at the start of [head] (10-byte
/// header + syncsafe size + optional footer), or 0 when [head] does not
/// start with an ID3v2 tag. Separate HLS audio renditions are commonly
/// raw ADTS segments each prefixed with an ID3 tag carrying the
/// segment timestamp; concatenating them verbatim leaves ID3 tags
/// mid-file, and Android's AAC extractor stops at the first internal
/// tag — v1.4.7 extracted only 133 frames (~3 s) of a 212 s video.
/// Segment concatenation strips the tag from each audio segment, and
/// the Kotlin muxer additionally scans ADTS parts frame-by-frame
/// skipping ID3 tags, so already-downloaded parts also extract fully.
int id3v2TagLength(List<int> head) {
  if (head.length < 10) return 0;
  if (head[0] != 0x49 || head[1] != 0x44 || head[2] != 0x33) return 0;
  // Syncsafe size: 7 bits per byte; a set high bit means not ID3v2.
  if ((head[6] | head[7] | head[8] | head[9]) & 0x80 != 0) return 0;
  final size = (head[6] << 21) | (head[7] << 14) | (head[8] << 7) | head[9];
  final footer = (head[5] & 0x10) != 0 ? 10 : 0;
  return 10 + size + footer;
}

/// Headroom added to both tracks' timestamps when muxing. Video samples
/// arrive in decode order; with B-frames their presentation timestamps
/// step backwards by the reorder delay (a few frames) after each P/I
/// frame. Shifting both tracks by this much keeps every B-frame PTS
/// >= 0 without clamping, so original PTS deltas survive exactly.
/// Clamping non-monotonic PTS to lastUs+1us (the old behaviour) bunched
/// every B-frame onto the preceding P-frame's timestamp — the picture
/// then advanced in GOP-sized bursts, which reads as low FPS / stutter
/// even though no frame was dropped. Mirrored in MainActivity.kt.
const muxPtsShiftUs = 250000;

/// Written presentation time for one video sample: a constant origin
/// shift only, never a monotonic clamp, so B-frame PTS deltas are
/// preserved exactly. Pure/testable mirror of the Kotlin muxer.
int muxVideoPtsUs({required int rawUs, required int originUs}) {
  final shifted = rawUs - originUs;
  return shifted < 0 ? 0 : shifted;
}

/// Timestamp origins for muxing two separately-downloaded renditions.
/// When both first timestamps exist and agree within 2 s they share one
/// clock, so a common origin preserves A/V sync. A bigger disagreement
/// means the renditions carry different clock offsets (e.g. video TS
/// starting at 10.03 s, raw-ADTS audio at 0, or a TS audio clock an hour
/// ahead): a common origin then parks one track far from 0 and the
/// player renders silence for the whole movie, so each track is aligned
/// to its own first timestamp instead — HLS renditions of one
/// presentation start at the same presentation time. Mirrored in
/// MainActivity.kt (muxMp4).
({int videoOriginUs, int audioOriginUs, bool alignedPerTrack})
    muxTimestampOrigins({
  required int firstVideoUs,
  required int firstAudioUs,
}) {
  if (firstVideoUs >= 0 &&
      firstAudioUs >= 0 &&
      (firstVideoUs - firstAudioUs).abs() <= 2000000) {
    final origin = (firstVideoUs < firstAudioUs ? firstVideoUs : firstAudioUs) -
        muxPtsShiftUs;
    return (
      videoOriginUs: origin,
      audioOriginUs: origin,
      alignedPerTrack: false,
    );
  }
  return (
    videoOriginUs: (firstVideoUs > 0 ? firstVideoUs : 0) - muxPtsShiftUs,
    audioOriginUs: (firstAudioUs > 0 ? firstAudioUs : 0) - muxPtsShiftUs,
    alignedPerTrack: true,
  );
}

/// Result of the platform muxMp4 call. Muxing is only a success when the
/// output provably carries audible-position audio: an audio track, audio
/// samples, an audio span covering at least half the video span (for
/// videos over 10 s) and a first audio timestamp within 2 s of the first
/// video timestamp. Counting samples alone let v1.4.6 complete a silent
/// movie (track + samples present, sound absent), so a mux without the
/// span/offset proof is unverified and must never complete a download.
class MuxResult {
  final bool success;
  final int videoSamples;
  final int audioSamples;
  final bool hasAudioTrack;
  final int videoDurationUs;
  final int audioDurationUs;
  final int firstVideoUs;
  final int firstAudioUs;
  final int audioSampleRate;
  final int audioChannels;
  final int adtsStripped;
  final bool videoPtsFallback;
  final bool fastMux;
  final String? error;
  const MuxResult({
    required this.success,
    this.videoSamples = 0,
    this.audioSamples = 0,
    this.hasAudioTrack = false,
    this.videoDurationUs = 0,
    this.audioDurationUs = 0,
    this.firstVideoUs = -1,
    this.firstAudioUs = -1,
    this.audioSampleRate = 0,
    this.audioChannels = 0,
    this.adtsStripped = 0,
    this.videoPtsFallback = false,
    this.fastMux = false,
    this.error,
  });
  bool get hasAudio {
    if (!success || audioSamples <= 0 || !hasAudioTrack) return false;
    if (firstVideoUs < 0 || firstAudioUs < 0) return false;
    if ((firstAudioUs - firstVideoUs).abs() > 2000000) return false;
    if (videoDurationUs > 10000000 && audioDurationUs * 2 < videoDurationUs) {
      return false;
    }
    return true;
  }

  /// Screenshot-friendly audio proof for the diagnostic line, e.g.
  /// "audio 337500 samples/7200s 48000Hz".
  String get audioDiag {
    final seconds = (audioDurationUs / 1000000).round();
    final rate = audioSampleRate > 0 ? ' ${audioSampleRate}Hz' : '';
    // Video fps proof from samples/span, so a screenshot settles
    // whether the muxed file really carries 30/60 fps.
    final fpsValue = videoDurationUs > 0 && videoSamples > 1
        ? (videoSamples * 1000000 / videoDurationUs).round()
        : 0;
    final fps = fpsValue >= 10
        ? ' • video ${fpsValue}fps${videoPtsFallback ? ' (pts-fallback)' : ''}'
            '${fastMux ? ' • fast' : ''}'
        : (fastMux ? ' • fast' : '');
    return 'audio $audioSamples samples/${seconds}s$rate$fps';
  }
}

MuxResult parseMuxResult(Object? raw) {
  if (raw is Map) {
    int field(String key, [int fallback = 0]) =>
        (raw[key] as num?)?.toInt() ?? fallback;
    return MuxResult(
      success: raw['success'] == true,
      videoSamples: field('videoSamples'),
      audioSamples: field('audioSamples'),
      hasAudioTrack: raw['hasAudioTrack'] == true,
      videoDurationUs: field('videoDurationUs'),
      audioDurationUs: field('audioDurationUs'),
      firstVideoUs: field('firstVideoUs', -1),
      firstAudioUs: field('firstAudioUs', -1),
      audioSampleRate: field('audioSampleRate'),
      audioChannels: field('audioChannels'),
      adtsStripped: field('adtsStripped'),
      videoPtsFallback: raw['videoPtsFallback'] == true,
      fastMux: raw['fastMux'] == true,
      error: raw['error']?.toString(),
    );
  }
  // Legacy boolean reply: no sample/track proof, so treat as unverified.
  return MuxResult(
    success: raw == true,
    error: raw == true ? 'Mux output not verified' : 'Mux failed',
  );
}

/// Exact mux failure detail with platform wrappers stripped. The Kotlin
/// muxer throws with the decisive numbers ("Audio too short: 0s vs video
/// 612s (28687 audio samples)"), but the method channel wraps that in
/// PlatformException(...) and Dart stringifies it — the wrapper must not
/// push the numbers past the tile's truncation point (v1.4.7 screenshot:
/// only the bilingual base text was readable, the detail was cut off).
String cleanMuxDetail(String? detail) {
  if (detail == null) return '';
  var out = detail.trim();
  final wrapped = RegExp(r'^PlatformException\([^,]+,\s*(.*?)(?:,\s*null)*\)$')
      .firstMatch(out);
  if (wrapped != null) out = wrapped.group(1)!.trim();
  out = out.replaceAll(RegExp(r'\s+'), ' ');
  return out;
}

/// Bilingual, user-visible mux failure (shown in the item error field;
/// the item stays resumable instead of completing without sound). The
/// exact detail comes FIRST so a screenshot always shows the numbers,
/// even if the tail is truncated.
String muxFailureMessage(String? detail, {bool retrying = false}) {
  final clean = cleanMuxDetail(detail);
  final base = retrying
      ? 'Audio merge failed, re-downloading audio to retry. / '
          'অডিও জোড়া দেওয়া যায়নি, আবার চেষ্টার জন্য অডিও নামানো হচ্ছে।'
      : 'Audio merge failed — tap resume to retry. / '
          'অডিও জোড়া দেওয়া যায়নি — আবার চেষ্টা করতে resume চাপুন।';
  return clean.isEmpty ? base : '$clean — $base';
}

/// Persisted HLS segment counters are only trustworthy when the part file
/// actually holds bytes; counters claiming done over a missing/empty part
/// (e.g. the v1.4.0 audio part that was never created) must reset so the
/// stream re-downloads instead of being skipped.
bool hlsCountersNeedReset({required int doneCount, required int onDiskBytes}) =>
    doneCount > 0 && onDiskBytes <= 0;

/// Parallel HLS segments live as individual files in a '<part>.segs'
/// directory; a segment file only appears (via rename from .tmp) once it
/// is fully downloaded, so existing segment files are resume-safe.
String hlsSegmentFileName(int index) => 'seg_$index';

int? hlsSegmentIndex(String fileName) {
  final m = RegExp(r'^seg_(\d+)$').firstMatch(fileName);
  return m == null ? null : int.parse(m.group(1)!);
}

/// How many leading segments are already concatenated into the part file
/// (legacy sequential downloads, or a previous run's prefix). With segment
/// files present, the persisted done-counter counts prefix + segment
/// files; without them it is all prefix — but only if the part actually
/// holds bytes, otherwise nothing is trusted and all segments re-fetch.
int hlsBaseSegmentCount({
  required int doneCount,
  required int segFileCount,
  required int partBytes,
}) {
  if (partBytes <= 0) return 0;
  if (segFileCount > 0) {
    final base = doneCount - segFileCount;
    return base > 0 ? base : 0;
  }
  return doneCount > 0 ? doneCount : 0;
}

/// Claim-based worker pool for parallel HLS segments: each index in
/// [todo] is claimed exactly once (single-isolate increment is atomic),
/// workers exit when the list is exhausted. Extracted for regression
/// tests (v1.4.3: downloads stuck at 0 B).
Future<void> runHlsWorkers(
  List<int> todo,
  int workers,
  Future<void> Function(int index) fetch,
) async {
  var next = 0;
  Future<void> worker() async {
    while (true) {
      if (next >= todo.length) return;
      final index = todo[next++];
      await fetch(index);
    }
  }

  final count = workers < 1 ? 1 : workers;
  await Future.wait([
    for (var i = 0; i < min(count, max(1, todo.length)); i++) worker(),
  ]);
}

/// Parallel HLS produced no bytes within the watchdog window; caller
/// retries the stream sequentially.
class _ParallelStalled implements Exception {
  const _ParallelStalled();
}

/// HLS segment workers. Parallel-by-default since v1.5.0 (user asked
/// for maximum network speed), but bounded and self-healing because
/// unbounded parallel fetches stalled real downloads at 0 B in
/// v1.4.2/v1.4.3:
///  - total concurrency across video+audio is capped (connections
///    setting, max 8 since v1.5.1; the experimental toggle raises
///    the cap to 12),
///  - a parallel stream that gets no bytes for 20 s, stalls for 30 s
///    mid-stream, or keeps hitting 403s aborts and retries the same
///    stream sequentially, keeping completed segment files,
///  - per-segment stall timeout (30 s), retry and playlist-refresh
///    caps are unchanged, as are the speed limiter and Wi-Fi-only.
int hlsWorkerBudget({
  required bool parallelEnabled,
  required int connections,
}) =>
    connections.clamp(1, parallelEnabled ? 12 : 8).toInt();

/// Split the total worker budget across concurrent streams (video
/// first: it carries most bytes). One stream gets the whole budget.
List<int> hlsWorkerSplit({
  required bool parallelEnabled,
  required int connections,
  required int streamCount,
}) {
  final budget = hlsWorkerBudget(
    parallelEnabled: parallelEnabled,
    connections: connections,
  );
  if (streamCount <= 1) return [budget];
  if (budget <= 2) return [1, 1];
  // Video carries ~90% of bytes: give it most workers (8 -> 6+2,
  // 6 -> 4+2, 4 -> 3+1) so audio segment latency never starves it.
  final audio = max(1, (budget / 4).round());
  return [budget - audio, audio];
}

int hlsWorkerCount({
  required bool parallelEnabled,
  required int connections,
}) =>
    hlsWorkerSplit(
      parallelEnabled: parallelEnabled,
      connections: connections,
      streamCount: 1,
    ).first;

/// Connections an item actually runs with: its creation-time snapshot,
/// raised to the current setting when the user has since increased it
/// (v1.5.1 — resuming an old item must not silently keep the old,
/// slower value). Never lowers a snapshot the user chose higher.
int effectiveConnections({
  required int itemConnections,
  required int currentSetting,
}) =>
    max(itemConnections, currentSetting);

/// Bilingual error shown when a download receives no bytes at all within
/// the hard timeout; the item stays resumable instead of hanging at 0 B.
String noBytesTimeoutMessage() =>
    'No data received for 30 seconds — tap resume to retry. / '
    '৩০ সেকেন্ডে কোনো ডেটা আসেনি — আবার চেষ্টা করতে resume চাপুন।';

/// Stream type shown on the tile diagnostic line. HLS = playlist/segments,
/// adaptive = direct googlevideo/fbcdn URL with paired audio (or a
/// video-page source), plain = ordinary direct file.
String streamTypeLabel({
  required bool isHls,
  required bool hasAudio,
  required String url,
}) {
  if (isHls) return 'HLS';
  if (hasAudio || needsSequentialChunks(url)) return 'adaptive';
  return 'plain';
}

/// Strip URLs (signed media URLs must never reach the UI/logs) and cap
/// length for the one-line diagnostic.
String sanitizeDiagDetail(String text) {
  var out = text
      .replaceAll(RegExp(r'https?://\S+'), '<url>')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (out.length > 160) out = '${out.substring(0, 160)}…';
  return out;
}

/// Short, screenshot-friendly description of a failure: HTTP status,
/// timeout, network error, or the extractor's own message.
String diagDetailForError(Object e) {
  if (e is HttpException) return sanitizeDiagDetail(e.message);
  if (e is TimeoutException) return 'timeout';
  if (e is SocketException) return 'network error';
  if (e is VideoExtractException) return sanitizeDiagDetail(e.message);
  return sanitizeDiagDetail('${e.runtimeType}: $e');
}

/// One-line diagnostic persisted on the item and shown under the status,
/// e.g. "HLS • playlist-video • HTTP 403 • retry 2 • refresh 1 • src IOS".
/// A screenshot then names the exact stage and cause (v1.4.5).
String formatDiagnostic({
  required String streamType,
  required String stage,
  String? detail,
  int retries = 0,
  int refreshes = 0,
  String? source,
}) {
  final parts = <String>[streamType, stage];
  if (detail != null && detail.isNotEmpty) parts.add(detail);
  if (retries > 0) parts.add('retry $retries');
  if (refreshes > 0) parts.add('refresh $refreshes');
  if (source != null && source.isNotEmpty) parts.add('src $source');
  return parts.join(' • ');
}

/// Error shown when the zero-byte watchdog fires. The real last failure
/// (HTTP 403, LOGIN_REQUIRED, refresh timeout…) wins over the generic
/// no-data text; login is only ever mentioned as optional — downloads
/// must work without login, so a bot wall is reported as exactly that.
String stallErrorMessage({String? detail, required bool loggedIn}) {
  if (detail == null || detail.isEmpty) return noBytesTimeoutMessage();
  if (isLoginWallText(detail)) {
    return 'YouTube bot wall without login ($detail) — tap resume to '
        'retry.${loginWallHint(loggedIn: loggedIn)} / login ছাড়া '
        'YouTube আটকেছে ($detail) — আবার চেষ্টা করতে resume চাপুন।';
  }
  return 'Download stopped: $detail — tap resume to retry. / '
      'Download থেমেছে: $detail — আবার চেষ্টা করতে resume চাপুন।';
}

/// A stored media/playlist URL is stale when its fetch time is unknown
/// (items created by older versions) or older than [maxAge]; stale URLs
/// are refreshed BEFORE the first playlist/segment fetch on resume.
bool urlIsStale({
  required int fetchedAtMs,
  required int nowMs,
  Duration maxAge = const Duration(hours: 1),
}) =>
    fetchedAtMs <= 0 || nowMs - fetchedAtMs > maxAge.inMilliseconds;

/// Total to show/use before the probe or playlist refines it: the exact
/// total when known, else the estimate, else -1 (unknown). Restart/resume
/// used to reset totalBytes to -1 and lose the estimate, so the tile
/// showed an unknown total for the whole connecting stage.
int initialTotalBytes({
  required int totalBytes,
  required int estimatedBytes,
}) =>
    totalBytes > 0 ? totalBytes : (estimatedBytes > 0 ? estimatedBytes : -1);

const Map<String, List<String>> kCategoryExts = {
  'Video': ['mp4', 'mkv', 'webm', 'avi', 'mov', 'm4v', '3gp', 'ts', 'm3u8'],
  'Music': ['mp3', 'm4a', 'aac', 'ogg', 'flac', 'wav', 'opus'],
  'Images': ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'svg'],
  'Documents': ['pdf', 'doc', 'docx', 'xls', 'xlsx', 'ppt', 'pptx', 'txt'],
  'Archives': ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'],
  'Apps': ['apk', 'aab', 'exe', 'msi', 'dmg'],
};

String categoryForFile(String fileName) {
  final ext =
      fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';
  for (final e in kCategoryExts.entries) {
    if (e.value.contains(ext)) return e.key;
  }
  return 'Other';
}

// ---------------------------------------------------------------------------
// Publishing completed files to public storage (v1.5.2)
//
// Completed files used to live only in the app-specific external dir
// (.../Android/data/<pkg>/files/SSDM), which MediaStore does not index:
// galleries and other players (incl. SS Player, which lists
// MediaStore.Video) never saw them, so a download was playable only
// from inside SSDM. Now every completed file is stream-copied into the
// public Download/SSDM folder through MediaStore, so every app can
// see and play it.
//
// Collection choice: everything is inserted into MediaStore.Downloads
// with RELATIVE_PATH Download/SSDM and the file's real MIME type.
// Inserting into MediaStore.Video with a Download/ relative path is
// rejected by MediaProvider (Video only allows DCIM/Movies/Pictures),
// but a video/* row inserted via Downloads still gets media_type=video
// in the shared MediaStore table, so MediaStore.Video queries (SS
// Player's library) DO return it. Same for audio/* and image/*.
// ---------------------------------------------------------------------------

/// Public folder (relative to the storage root) completed files are
/// published into on API 29+; on API <29 the same folder under the
/// public Downloads directory.
const String kPublicRelativePath = 'Download/SSDM';

const Map<String, String> kMimeTypes = {
  // Video
  'mp4': 'video/mp4',
  'm4v': 'video/mp4',
  'mkv': 'video/x-matroska',
  'webm': 'video/webm',
  'avi': 'video/x-msvideo',
  'mov': 'video/quicktime',
  '3gp': 'video/3gpp',
  '3gpp': 'video/3gpp',
  'ts': 'video/mp2t',
  'm2ts': 'video/mp2t',
  'mpg': 'video/mpeg',
  'mpeg': 'video/mpeg',
  'wmv': 'video/x-ms-wmv',
  'flv': 'video/x-flv',
  'm3u8': 'application/vnd.apple.mpegurl',
  // Audio
  'mp3': 'audio/mpeg',
  'm4a': 'audio/mp4',
  'aac': 'audio/aac',
  'ogg': 'audio/ogg',
  'oga': 'audio/ogg',
  'opus': 'audio/opus',
  'flac': 'audio/flac',
  'wav': 'audio/x-wav',
  'amr': 'audio/amr',
  'mid': 'audio/midi',
  'midi': 'audio/midi',
  // Images
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'png': 'image/png',
  'gif': 'image/gif',
  'webp': 'image/webp',
  'bmp': 'image/bmp',
  'svg': 'image/svg+xml',
  'heic': 'image/heic',
  'heif': 'image/heif',
  // Documents / text
  'pdf': 'application/pdf',
  'txt': 'text/plain',
  'srt': 'text/plain',
  'csv': 'text/csv',
  'html': 'text/html',
  'htm': 'text/html',
  'json': 'application/json',
  'doc': 'application/msword',
  'docx':
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  'xls': 'application/vnd.ms-excel',
  'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  'ppt': 'application/vnd.ms-powerpoint',
  'pptx':
      'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  // Archives / apps / other
  'zip': 'application/zip',
  'rar': 'application/x-rar-compressed',
  '7z': 'application/x-7z-compressed',
  'tar': 'application/x-tar',
  'gz': 'application/gzip',
  'bz2': 'application/x-bzip2',
  'xz': 'application/x-xz',
  'apk': 'application/vnd.android.package-archive',
  'aab': 'application/octet-stream',
  'exe': 'application/octet-stream',
  'msi': 'application/octet-stream',
  'dmg': 'application/octet-stream',
  'iso': 'application/octet-stream',
  'torrent': 'application/x-bittorrent',
};

/// MIME type for [fileName] by extension (case-insensitive, path
/// prefixes ignored). Unknown / extensionless files are octet-stream:
/// they still land in public Downloads, just in no media library.
String mimeTypeForFile(String fileName) {
  final base = fileName.split('/').last.split('\\').last;
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return 'application/octet-stream';
  return kMimeTypes[base.substring(dot + 1).toLowerCase()] ??
      'application/octet-stream';
}

/// Which MediaStore media library a published file also appears in
/// ('video' / 'audio' / 'images'), or null when it is Downloads-only.
/// Driven by the MIME type MediaProvider derives media_type from, so a
/// video/* file published via Downloads is listed by MediaStore.Video
/// (SS Player) even though it physically sits in Download/SSDM.
String? mediaLibraryForFile(String fileName) {
  final mime = mimeTypeForFile(fileName);
  if (mime.startsWith('video/')) return 'video';
  if (mime.startsWith('audio/')) return 'audio';
  if (mime.startsWith('image/')) return 'images';
  return null;
}

/// How a completed file will be published: always the Downloads
/// collection under [kPublicRelativePath] (see the note above), with
/// the real MIME type so media libraries pick it up.
({String collection, String relativePath, String mimeType, String? library})
    publishPlanForFile(String fileName) => (
          collection: 'downloads',
          relativePath: kPublicRelativePath,
          mimeType: mimeTypeForFile(fileName),
          library: mediaLibraryForFile(fileName),
        );

/// Public display path for a published file, e.g.
/// "Download/SSDM/movie.mp4". [actualName] is the name MediaStore
/// really used (it de-duplicates collisions itself); only its last
/// path segment is trusted.
String publicDisplayPath(String actualName) =>
    '$kPublicRelativePath/${actualName.split('/').last.split('\\').last}';

/// Result of the native publishToDownloads call.
class PublishResult {
  final bool success;
  final String? uri; // content:// URI other apps open the file through
  final String? displayPath; // Download/SSDM/<actual name>
  final String? fileName; // actual name MediaStore used
  final int sizeBytes;
  final String? error;
  const PublishResult({
    required this.success,
    this.uri,
    this.displayPath,
    this.fileName,
    this.sizeBytes = 0,
    this.error,
  });
}

/// Parse the platform reply. Success requires a usable URI: a reply
/// claiming success without one is treated as failure, so the app-dir
/// copy is kept and the publish can be retried.
PublishResult parsePublishResult(Object? raw) {
  if (raw is Map) {
    final uri = raw['uri']?.toString();
    final ok = raw['success'] == true && uri != null && uri.isNotEmpty;
    final name = raw['fileName']?.toString();
    return PublishResult(
      success: ok,
      uri: ok ? uri : null,
      displayPath: ok
          ? (raw['displayPath']?.toString() ??
              (name == null ? null : publicDisplayPath(name)))
          : null,
      fileName: name,
      sizeBytes: (raw['sizeBytes'] as num?)?.toInt() ?? 0,
      error: ok
          ? null
          : (raw['error']?.toString() ?? 'Publish failed, no URI returned'),
    );
  }
  return const PublishResult(
    success: false,
    error: 'Publish failed, no reply from system',
  );
}

/// Whether a completed item still needs publishing to public storage:
/// completed, no published URI recorded, and a local file path to copy
/// from. Already-published items are never re-published (no duplicates).
bool needsPublish({
  required bool completed,
  required String? publishedUri,
  required String? localPath,
}) =>
    completed &&
    (publishedUri == null || publishedUri.isEmpty) &&
    localPath != null &&
    localPath.isNotEmpty;

/// Expand batch pattern like file[01-10].zip into URLs.
List<String> expandBatchPattern(String pattern) {
  final re = RegExp(r'\[(\d+)-(\d+)\]');
  final m = re.firstMatch(pattern);
  if (m == null) return [pattern];
  final startS = m.group(1)!;
  final endS = m.group(2)!;
  final start = int.parse(startS);
  final end = int.parse(endS);
  if (end < start || end - start > 999) return [pattern];
  final width = max(startS.length, endS.length);
  return [
    for (var i = start; i <= end; i++)
      pattern.replaceRange(m.start, m.end, i.toString().padLeft(width, '0')),
  ];
}

bool isBatchPattern(String s) => RegExp(r'\[\d+-\d+\]').hasMatch(s);

/// Make a filesystem-safe file name.
///
/// Truncation is by UTF-8 byte length, not character count: filesystems
/// limit names to 255 bytes and e.g. Bengali characters take 3 bytes each,
/// so a 180-character Bengali title overflowed and file creation failed
/// with PathNotFoundException. The cap is 110 bytes total (leaving room for
/// the ".ssdm.part" suffix and " (1)" de-duplication), the extension is
/// preserved, and a multi-byte character is never split.
String sanitizeFileName(String name) {
  const maxBytes = 110;
  var out = name
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');
  if (out.isEmpty) out = 'download';
  if (utf8.encode(out).length <= maxBytes) return out;
  // Split off a plausible extension so it survives truncation.
  var stem = out;
  var ext = '';
  final dot = out.lastIndexOf('.');
  if (dot > 0) {
    final candidate = out.substring(dot);
    if (candidate.length <= 11 && !candidate.contains(' ')) {
      stem = out.substring(0, dot);
      ext = candidate;
    }
  }
  final budget = maxBytes - utf8.encode(ext).length;
  final buf = StringBuffer();
  var used = 0;
  for (final rune in stem.runes) {
    final ch = String.fromCharCode(rune);
    final len = utf8.encode(ch).length;
    if (used + len > budget) break;
    buf.write(ch);
    used += len;
  }
  var truncated = buf.toString().trim().replaceAll(RegExp(r'[. ]+$'), '');
  if (truncated.isEmpty) truncated = 'download';
  return '$truncated$ext';
}

String fileNameFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri != null && uri.pathSegments.isNotEmpty) {
    final last = Uri.decodeComponent(uri.pathSegments.last);
    if (last.isNotEmpty && last.contains('.')) return sanitizeFileName(last);
    if (last.isNotEmpty) return sanitizeFileName(last);
  }
  return 'download.bin';
}

String? firstUrlInText(String text) {
  final m = RegExp(r'https?://[^\s]+').firstMatch(text);
  return m?.group(0);
}

// ---------------------------------------------------------------------------
// Strings (English / বাংলা)
// ---------------------------------------------------------------------------

const Map<String, Map<String, String>> kStrings = {
  'en': {
    'appTitle': 'SS Download Manager',
    'addDownload': 'Add download',
    'url': 'Download URL',
    'paste': 'Paste',
    'fileNameOptional': 'File name (optional)',
    'cancel': 'Cancel',
    'download': 'Download',
    'fetchVideo': 'Fetch video',
    'fetching': 'Fetching video info…',
    'chooseQuality': 'Choose quality',
    'videoDetected': 'Video link detected — fetch formats to pick quality.',
    'batchHint': 'Batch pattern supported, e.g. file[01-10].zip',
    'invalidUrl': 'Please enter a valid http(s) URL.',
    'duplicateTitle': 'Already in list',
    'duplicateBody': 'This URL is already in your download list. Add again?',
    'addAnyway': 'Add anyway',
    'all': 'All',
    'search': 'Search downloads',
    'empty': 'No downloads yet. Tap + to add one.',
    'settings': 'Settings',
    'connections': 'Connections per download',
    'concurrent': 'Max concurrent downloads',
    'speedLimit': 'Speed limit (KB/s, 0 = unlimited)',
    'theme': 'Theme',
    'language': 'Language',
    'system': 'System',
    'light': 'Light',
    'dark': 'Dark',
    'saveFolder': 'Save folder',
    'pause': 'Pause',
    'resume': 'Resume',
    'restart': 'Restart',
    'delete': 'Delete',
    'deleteFileToo': 'Also delete downloaded file',
    'copyUrl': 'Copy URL',
    'openFile': 'Open file',
    'properties': 'Properties',
    'close': 'Close',
    'ok': 'OK',
    'queued': 'Queued',
    'downloading': 'Downloading',
    'paused': 'Paused',
    'completed': 'Completed',
    'failed': 'Failed',
    'totalDownloaded': 'Total downloaded',
    'activeSpeed': 'Speed',
    'clipboardFound': 'Link found in clipboard',
    'addIt': 'Add',
    'sha256': 'SHA-256',
    'compute': 'Compute',
    'size': 'Size',
    'path': 'Path',
    'status': 'Status',
    'linkDetected': 'Link detected — Download?',
    'downloads': 'Downloads',
    'browser': 'Browser',
    'pauseAll': 'Pause all',
    'resumeAll': 'Resume all',
    'wifiOnly': 'Wi-Fi only downloads',
    'folderName': 'Download folder name',
    'torrentTitle': 'Torrent / magnet link',
    'torrentBody':
        'SSDM does not have a built-in torrent engine yet (planned). Open this link in an installed torrent app?',
    'openTorrentApp': 'Open torrent app',
    'downloadTorrentFile': 'Download .torrent file',
    'detectedMedia': 'Detected media',
    'noTorrentApp':
        'No torrent app found. Install one (e.g. LibreTorrent) and try again.',
    'completedSnack': 'Download completed',
    'wifiBlocked': 'Waiting for Wi-Fi (Wi-Fi only is on)',
    'freeNote': 'Completely free. No serial, no trial, no popups.',
    'checkUpdates': 'Check for updates',
    'checkingUpdates': 'Checking for updates…',
    'upToDate': 'You are on the latest version',
    'updateAvailable': 'Update available',
    'updateDownloadInstall': 'Download & install',
    'updateLater': 'Later',
    'updateFailed': 'Could not check for updates. Check your connection.',
    'updateDownloading': 'Downloading update…',
    'updateInstallPermission':
        'Allow SSDM to install apps, then tap Download & install again.',
    'ytLogin': 'YouTube login (optional)',
    'ytLoggedIn': 'Logged in — downloads use your YouTube session',
    'ytNotLoggedIn': 'Not logged in (optional — downloads work without login)',
    'ytLoginButton': 'Log in via Browser',
    'ytClearLogin': 'Clear YouTube login',
    'merging': 'Merging audio…',
    'connecting': 'Connecting…',
    'publishing': 'Saving to Downloads…',
    'publishedNote': 'Saved to Download/SSDM — visible to all apps',
    'publishFailedNote':
        'Saved in app folder only — tap to retry saving to Downloads',
    'saveToDownloads': 'Save to Downloads/SSDM',
    'publishExisting': 'Save completed files to Downloads/SSDM',
    'publishExistingHint':
        'Completed downloads are saved to Download/SSDM so every app/player can play them.',
    'publishAllSaved': 'All completed files are in Download/SSDM',
    'publishPendingCount': 'completed file(s) not in Downloads yet',
    'publishNow': 'Save now',
    'publishingExisting': 'Saving completed files to Downloads…',
    'publishDoneCount': 'saved to Downloads',
    'publishFailedCount': 'could not be saved (kept in app folder)',
    'openFailed': 'Could not open this file with any app.',
    'parallelSegments': 'Parallel segments (experimental)',
    'parallelSegmentsHint':
        'Extra parallel HLS segments (up to 12 connections). Downloads already use parallel segments (up to 8) with automatic sequential fallback; this only raises the cap.',
    'back': 'Back',
    'forward': 'Forward',
    'reload': 'Reload',
    'newTab': 'New tab',
    'tabs': 'Tabs',
    'bookmarks': 'Bookmarks',
    'addBookmark': 'Add bookmark',
    'noBookmarks': 'No bookmarks yet',
    'adBlocker': 'Ad blocker (blocked)',
    'externalSite': 'Open another website?',
    'externalSiteBody':
        'This page is trying to take you to a different website (often an ad). Allow it?',
    'allow': 'Allow',
    'block': 'Block',
  },
  'bn': {
    'appTitle': 'SS Download Manager',
    'addDownload': 'ডাউনলোড যোগ করুন',
    'url': 'ডাউনলোড URL',
    'paste': 'পেস্ট',
    'fileNameOptional': 'ফাইলের নাম (ঐচ্ছিক)',
    'cancel': 'বাতিল',
    'download': 'ডাউনলোড',
    'fetchVideo': 'ভিডিও খুঁজুন',
    'fetching': 'ভিডিওর তথ্য আনা হচ্ছে…',
    'chooseQuality': 'কোয়ালিটি বেছে নিন',
    'videoDetected':
        'ভিডিও লিংক পাওয়া গেছে — কোয়ালিটি বেছে নিতে ফরম্যাট আনুন।',
    'batchHint': 'ব্যাচ প্যাটার্ন চলবে, যেমন file[01-10].zip',
    'invalidUrl': 'সঠিক http(s) URL দিন।',
    'duplicateTitle': 'ইতিমধ্যে তালিকায় আছে',
    'duplicateBody': 'এই URL ইতিমধ্যে আপনার তালিকায় আছে। আবার যোগ করবেন?',
    'addAnyway': 'তবুও যোগ করুন',
    'all': 'সব',
    'search': 'ডাউনলোড খুঁজুন',
    'empty': 'এখনো কোনো ডাউনলোড নেই। + চাপ দিয়ে যোগ করুন।',
    'settings': 'সেটিংস',
    'connections': 'প্রতি ডাউনলোডে কানেকশন',
    'concurrent': 'সর্বোচ্চ একসাথে ডাউনলোড',
    'speedLimit': 'স্পিড লিমিট (KB/s, 0 = আনলিমিটেড)',
    'theme': 'থিম',
    'language': 'ভাষা',
    'system': 'সিস্টেম',
    'light': 'লাইট',
    'dark': 'ডার্ক',
    'saveFolder': 'সেভ ফোল্ডার',
    'pause': 'থামান',
    'resume': 'আবার শুরু',
    'restart': 'নতুন করে শুরু',
    'delete': 'মুছে ফেলুন',
    'deleteFileToo': 'ডাউনলোড করা ফাইলও মুছুন',
    'copyUrl': 'URL কপি',
    'openFile': 'ফাইল খুলুন',
    'properties': 'বিবরণ',
    'close': 'বন্ধ করুন',
    'ok': 'ঠিক আছে',
    'queued': 'অপেক্ষায়',
    'downloading': 'ডাউনলোড হচ্ছে',
    'paused': 'থামানো',
    'completed': 'সম্পূর্ণ',
    'failed': 'ব্যর্থ',
    'totalDownloaded': 'মোট ডাউনলোড',
    'activeSpeed': 'স্পিড',
    'clipboardFound': 'ক্লিপবোর্ডে লিংক পাওয়া গেছে',
    'addIt': 'যোগ করুন',
    'sha256': 'SHA-256',
    'compute': 'হিসাব করুন',
    'size': 'আকার',
    'path': 'পথ',
    'status': 'অবস্থা',
    'linkDetected': 'লিংক পাওয়া গেছে — ডাউনলোড করবেন?',
    'downloads': 'ডাউনলোড',
    'browser': 'ব্রাউজার',
    'pauseAll': 'সব থামান',
    'resumeAll': 'সব আবার শুরু',
    'wifiOnly': 'শুধু Wi-Fi-তে ডাউনলোড',
    'folderName': 'ডাউনলোড ফোল্ডারের নাম',
    'torrentTitle': 'টরেন্ট / ম্যাগনেট লিংক',
    'torrentBody':
        'SSDM-এ এখনো বিল্ট-ইন টরেন্ট ইঞ্জিন নেই (পরিকল্পনায় আছে)। ইনস্টল করা টরেন্ট অ্যাপে খুলবেন?',
    'openTorrentApp': 'টরেন্ট অ্যাপ খুলুন',
    'downloadTorrentFile': '.torrent ফাইল ডাউনলোড',
    'detectedMedia': 'পাওয়া মিডিয়া',
    'noTorrentApp':
        'কোনো টরেন্ট অ্যাপ পাওয়া যায়নি। একটি ইনস্টল করে আবার চেষ্টা করুন।',
    'completedSnack': 'ডাউনলোড সম্পূর্ণ',
    'wifiBlocked': 'Wi-Fi-এর অপেক্ষায় (শুধু Wi-Fi চালু আছে)',
    'freeNote': 'সম্পূর্ণ ফ্রি। সিরিয়াল নেই, ট্রায়াল নেই, পপআপ নেই।',
    'checkUpdates': 'আপডেট চেক করুন',
    'checkingUpdates': 'আপডেট চেক হচ্ছে…',
    'upToDate': 'আপনি সর্বশেষ ভার্সনেই আছেন',
    'updateAvailable': 'নতুন আপডেট আছে',
    'updateDownloadInstall': 'ডাউনলোড ও ইনস্টল',
    'updateLater': 'পরে',
    'updateFailed': 'আপডেট চেক করা যায়নি। নেটওয়ার্ক চেক করুন।',
    'updateDownloading': 'আপডেট ডাউনলোড হচ্ছে…',
    'updateInstallPermission':
        'SSDM-কে অ্যাপ ইনস্টলের অনুমতি দিন, তারপর আবার ডাউনলোড ও ইনস্টল চাপুন।',
    'ytLogin': 'YouTube লগইন (ঐচ্ছিক)',
    'ytLoggedIn': 'লগইন করা আছে — আপনার YouTube session ব্যবহার হবে',
    'ytNotLoggedIn': 'লগইন নেই (ঐচ্ছিক — লগইন ছাড়াই download হয়)',
    'ytLoginButton': 'Browser দিয়ে লগইন করুন',
    'ytClearLogin': 'YouTube লগইন মুছুন',
    'merging': 'অডিও জোড়া দেওয়া হচ্ছে…',
    'connecting': 'সংযোগ হচ্ছে…',
    'publishing': 'Downloads এ রাখা হচ্ছে…',
    'publishedNote': 'Download/SSDM এ রাখা হয়েছে — সব অ্যাপ দেখতে পাবে',
    'publishFailedNote':
        'শুধু অ্যাপের ফোল্ডারে আছে — Downloads এ রাখতে আবার চাপুন',
    'saveToDownloads': 'Downloads/SSDM এ রাখুন',
    'publishExisting': 'সম্পূর্ণ ফাইল Downloads/SSDM এ রাখুন',
    'publishExistingHint':
        'সম্পূর্ণ ডাউনলোড Download/SSDM এ রাখা হয়, যাতে সব অ্যাপ/player চালাতে পারে।',
    'publishAllSaved': 'সব সম্পূর্ণ ফাইল Download/SSDM এ আছে',
    'publishPendingCount': 'সম্পূর্ণ ফাইল এখনো Downloads এ যায়নি',
    'publishNow': 'এখনই রাখুন',
    'publishingExisting': 'সম্পূর্ণ ফাইল Downloads এ রাখা হচ্ছে…',
    'publishDoneCount': 'Downloads এ রাখা হয়েছে',
    'publishFailedCount': 'রাখা যায়নি (অ্যাপের ফোল্ডারেই আছে)',
    'openFailed': 'কোনো অ্যাপ দিয়ে ফাইলটি খোলা যায়নি।',
    'parallelSegments': 'Parallel segments (পরীক্ষামূলক)',
    'parallelSegmentsHint':
        'আরও বেশি parallel HLS segment (সর্বোচ্চ 12 connection)। Download এমনিতেই parallel হয় (সর্বোচ্চ 8), আটকালে নিজে sequential-এ ফিরে যায়; এটা শুধু cap বাড়ায়।',
    'back': 'পিছনে (Back)',
    'forward': 'সামনে (Forward)',
    'reload': 'Reload',
    'newTab': 'নতুন Tab',
    'tabs': 'Tab সমূহ',
    'bookmarks': 'Bookmark সমূহ',
    'addBookmark': 'Bookmark যোগ করুন',
    'noBookmarks': 'এখনো কোনো bookmark নেই',
    'adBlocker': 'Ad blocker (block হয়েছে)',
    'externalSite': 'অন্য website-এ যাবেন?',
    'externalSiteBody':
        'এই page আপনাকে অন্য website-এ নিয়ে যেতে চাইছে (সাধারণত ad)। Allow করবেন?',
    'allow': 'Allow করুন',
    'block': 'Block করুন',
  },
};

// ---------------------------------------------------------------------------
// Models
// ---------------------------------------------------------------------------

enum DlStatus { queued, downloading, paused, completed, failed }

class Segment {
  int start;
  int end; // inclusive
  int downloaded;
  Segment(this.start, this.end, [this.downloaded = 0]);
  int get length => end - start + 1;
  bool get done => downloaded >= length;
  Map<String, dynamic> toJson() => {'s': start, 'e': end, 'd': downloaded};
  factory Segment.fromJson(Map<String, dynamic> j) =>
      Segment(j['s'] as int, j['e'] as int, (j['d'] as num?)?.toInt() ?? 0);
}

class DownloadItem {
  final String id;
  String url;
  String fileName;
  int totalBytes; // -1 unknown; includes audioBytes when paired
  String? audioUrl; // paired audio stream to mux in (YouTube adaptive)
  String? sourceUrl; // original page URL (YouTube) for refreshing 403 URLs
  int? formatHeight; // chosen video height, to re-match after refresh
  int? formatFps; // chosen fps, so a URL refresh never downgrades 60->30
  int audioBytes; // expected audio size, 0 unknown/none
  int audioDownloaded = 0;
  int videoBytes; // size of the main (video) stream alone, -1 unknown
  int estimatedBytes; // estimated final size (bitrate x duration), 0 unknown
  int formatBitrate; // chosen format bitrate (bps), 0 unknown; HLS estimate
  bool isHls; // url/audioUrl are HLS playlists; download TS segments
  int hlsSegDone; // HLS video (or audio-only) segments already on disk
  int hlsAudioSegDone; // HLS paired-audio segments already on disk
  int finalBytes; // actual final file size once completed, 0 before
  String? phase; // finalize phase, e.g. 'merging' while muxing audio
  // Persisted diagnostic line parts (v1.4.5): exact stage + last failure,
  // shown small under the status so a screenshot is decisive.
  String? diagStage;
  String? diagDetail;
  int diagRetries = 0;
  int diagRefreshes = 0;
  String? extractorSource; // VISIONOS/IOS/NewPipe/... that issued the URL
  int urlFetchedAt = 0; // ms epoch the media URL was fetched; 0 = unknown
  List<Segment> segments;
  DlStatus status;
  String? error;
  String? savePath; // primary location: app-dir path, then public path
  String? dirPath;
  // Public-storage publishing (v1.5.2): once the completed file has
  // been copied to Download/SSDM via MediaStore, [publishedUri] is the
  // content:// URI every app opens it through and [publishedPath] the
  // public display path. Persisted so an already-published file is
  // never published (duplicated) again. [localPath] is the app-dir
  // copy while it still exists (kept when publishing fails, deleted
  // after a verified publish so a 6 GB file is not stored twice).
  // [publishError] is the visible note when publishing failed; the
  // item is still Completed and publishing retries on tap/resume.
  String? publishedUri;
  String? publishedPath;
  String? localPath;
  String? publishError;
  final int createdAt;
  int connections;
  double speedBps = 0;
  bool pauseRequested = false;
  HttpClient? activeClient;
  // Transient per-run state (never persisted): bytes actually received
  // since this run started (drives the Connecting phase + 30 s zero-byte
  // hard timeout) and whether that timeout already fired.
  int bytesReceivedThisRun = 0;
  int mergePercent = -1; // transient mux progress 0-100, -1 unknown
  bool publishing = false; // transient: copying to Download/SSDM now
  int publishPercent = -1; // transient publish progress 0-100
  bool stallTimeoutRequested = false;
  // Media requests go out WITHOUT cookies by default (login must not be
  // required, and stale saved cookies can themselves cause 403s). On a
  // 403 the mode toggles once — with cookies if they exist, or back to
  // without — before any URL refresh is attempted.
  bool useCookiesForMedia = false;
  bool cookieModeToggled = false;
  int _lastBytes = 0;
  int _lastMs = 0;

  DownloadItem({
    required this.id,
    required this.url,
    required this.fileName,
    this.totalBytes = -1,
    List<Segment>? segments,
    this.status = DlStatus.queued,
    this.error,
    this.savePath,
    this.dirPath,
    required this.createdAt,
    this.connections = 6,
    this.audioUrl,
    this.sourceUrl,
    this.formatHeight,
    this.formatFps,
    this.audioBytes = 0,
    this.audioDownloaded = 0,
    this.videoBytes = -1,
    this.estimatedBytes = 0,
    this.formatBitrate = 0,
    this.isHls = false,
    this.hlsSegDone = 0,
    this.hlsAudioSegDone = 0,
    this.finalBytes = 0,
    this.phase,
    this.diagStage,
    this.diagDetail,
    this.diagRetries = 0,
    this.diagRefreshes = 0,
    this.extractorSource,
    this.urlFetchedAt = 0,
    this.publishedUri,
    this.publishedPath,
    this.localPath,
    this.publishError,
  }) : segments = segments ?? [];

  bool get isPublished => publishedUri != null && publishedUri!.isNotEmpty;

  /// App-dir copy to publish from / open locally: the tracked
  /// [localPath], else (items completed before v1.5.2) [savePath]
  /// while the file has not been published yet.
  String? get localFilePath => localPath ?? (isPublished ? null : savePath);

  bool get needsPublishing => needsPublish(
        completed: status == DlStatus.completed,
        publishedUri: publishedUri,
        localPath: localFilePath,
      );

  int get downloadedBytes => finalBytes > 0
      ? finalBytes
      : segments.fold(0, (a, s) => a + s.downloaded) + audioDownloaded;

  /// Exact total when known, else the estimate (never a bare unknown
  /// while an estimate exists).
  int get displayTotalBytes =>
      initialTotalBytes(totalBytes: totalBytes, estimatedBytes: estimatedBytes);
  double get progress => displayTotalBytes > 0
      ? (downloadedBytes / displayTotalBytes).clamp(0, 1)
      : 0;
  String get category => categoryForFile(fileName);

  /// Diagnostic line for the tile, or null before the first run.
  String? get diagnosticLine => diagStage == null
      ? null
      : formatDiagnostic(
          streamType: streamTypeLabel(
            isHls: isHls,
            hasAudio: audioUrl != null,
            url: url,
          ),
          stage: diagStage!,
          detail: diagDetail,
          retries: diagRetries,
          refreshes: diagRefreshes,
          source: extractorSource,
        );

  void tickSpeed() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final bytes = downloadedBytes;
    if (_lastMs > 0 && now > _lastMs) {
      final inst = (bytes - _lastBytes) * 1000 / (now - _lastMs);
      speedBps = speedBps == 0 ? inst : speedBps * 0.7 + inst * 0.3;
    }
    _lastBytes = bytes;
    _lastMs = now;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'fileName': fileName,
        'totalBytes': totalBytes,
        'segments': segments.map((s) => s.toJson()).toList(),
        'status': status.name,
        'error': error,
        'savePath': savePath,
        'dirPath': dirPath,
        'createdAt': createdAt,
        'connections': connections,
        'audioUrl': audioUrl,
        'sourceUrl': sourceUrl,
        'formatHeight': formatHeight,
        'formatFps': formatFps,
        'audioBytes': audioBytes,
        'audioDownloaded': audioDownloaded,
        'videoBytes': videoBytes,
        'estimatedBytes': estimatedBytes,
        'formatBitrate': formatBitrate,
        'isHls': isHls,
        'hlsSegDone': hlsSegDone,
        'hlsAudioSegDone': hlsAudioSegDone,
        'finalBytes': finalBytes,
        'phase': phase,
        'diagStage': diagStage,
        'diagDetail': diagDetail,
        'diagRetries': diagRetries,
        'diagRefreshes': diagRefreshes,
        'extractorSource': extractorSource,
        'urlFetchedAt': urlFetchedAt,
        'publishedUri': publishedUri,
        'publishedPath': publishedPath,
        'localPath': localPath,
        'publishError': publishError,
      };

  factory DownloadItem.fromJson(Map<String, dynamic> j) {
    var st = DlStatus.values.firstWhere(
      (e) => e.name == j['status'],
      orElse: () => DlStatus.paused,
    );
    if (st == DlStatus.downloading || st == DlStatus.queued) {
      st = DlStatus.paused; // resume manually after restart
    }
    return DownloadItem(
      id: j['id'] as String,
      url: j['url'] as String,
      fileName: j['fileName'] as String,
      totalBytes: (j['totalBytes'] as num?)?.toInt() ?? -1,
      segments: ((j['segments'] as List?) ?? [])
          .map((e) => Segment.fromJson(e as Map<String, dynamic>))
          .toList(),
      status: st,
      error: j['error'] as String?,
      savePath: j['savePath'] as String?,
      dirPath: j['dirPath'] as String?,
      createdAt: (j['createdAt'] as num?)?.toInt() ?? 0,
      connections: (j['connections'] as num?)?.toInt() ?? 6,
      audioUrl: j['audioUrl'] as String?,
      sourceUrl: j['sourceUrl'] as String?,
      formatHeight: (j['formatHeight'] as num?)?.toInt(),
      formatFps: (j['formatFps'] as num?)?.toInt(),
      audioBytes: (j['audioBytes'] as num?)?.toInt() ?? 0,
      audioDownloaded: (j['audioDownloaded'] as num?)?.toInt() ?? 0,
      videoBytes: (j['videoBytes'] as num?)?.toInt() ?? -1,
      estimatedBytes: (j['estimatedBytes'] as num?)?.toInt() ?? 0,
      formatBitrate: (j['formatBitrate'] as num?)?.toInt() ?? 0,
      isHls: j['isHls'] as bool? ?? false,
      hlsSegDone: (j['hlsSegDone'] as num?)?.toInt() ?? 0,
      hlsAudioSegDone: (j['hlsAudioSegDone'] as num?)?.toInt() ?? 0,
      finalBytes: (j['finalBytes'] as num?)?.toInt() ?? 0,
      phase: j['phase'] as String?,
      diagStage: j['diagStage'] as String?,
      diagDetail: j['diagDetail'] as String?,
      diagRetries: (j['diagRetries'] as num?)?.toInt() ?? 0,
      diagRefreshes: (j['diagRefreshes'] as num?)?.toInt() ?? 0,
      extractorSource: j['extractorSource'] as String?,
      urlFetchedAt: (j['urlFetchedAt'] as num?)?.toInt() ?? 0,
      publishedUri: j['publishedUri'] as String?,
      publishedPath: j['publishedPath'] as String?,
      localPath: j['localPath'] as String?,
      publishError: j['publishError'] as String?,
    );
  }
}

// ---------------------------------------------------------------------------
// Global speed limiter (token pacing)
// ---------------------------------------------------------------------------

class SpeedLimiter {
  int limitKBs = 0; // 0 = unlimited
  DateTime _nextSlot = DateTime.now();
  Future<void> _chain = Future.value();

  Future<void> acquire(int bytes) {
    if (limitKBs <= 0) return Future.value();
    final completer = Completer<void>();
    _chain = _chain.then((_) async {
      final now = DateTime.now();
      if (_nextSlot.isBefore(now)) _nextSlot = now;
      final wait = _nextSlot.difference(now);
      final durationMs = (bytes / (limitKBs * 1024) * 1000).ceil();
      _nextSlot = _nextSlot.add(Duration(milliseconds: durationMs));
      if (wait.inMilliseconds > 0) await Future.delayed(wait);
      completer.complete();
    });
    return completer.future;
  }
}

// ---------------------------------------------------------------------------
// Download manager / engine
// ---------------------------------------------------------------------------

class DownloadManager extends ChangeNotifier {
  final List<DownloadItem> items = [];
  final SpeedLimiter limiter = SpeedLimiter();
  SharedPreferences? _prefs;
  Directory? saveDir;

  int connections = 6;
  int maxConcurrent = 2;
  ThemeMode themeMode = ThemeMode.system;
  String language = 'en';
  String? lastClipboardOffered;
  bool wifiOnly = false;
  bool parallelSegments =
      false; // experimental, default OFF (see hlsWorkerCount)
  bool wifiBlocked = false;

  /// One-shot navigation requests consumed by HomePage/BrowserPage
  /// (Settings "Log in via Browser" jumps to the Browser tab on YouTube).
  int? requestedTab;
  String? pendingBrowserUrl;

  bool get youtubeLoggedIn => VideoSession.isLoggedIn;
  String folderName = 'SSDM';
  void Function(DownloadItem)? onItemCompleted;
  Timer? _persistTimer;
  Timer? _uiTimer;

  // Foreground-service state (background downloads): started when the
  // first download becomes active, updated throttled, stopped when none
  // remain. All platform calls are best-effort (try/catch).
  final Map<String, Timer> _zeroByteTimers = {};
  bool _serviceRunning = false;
  bool _notifPermissionRequested = false;
  DateTime _lastServiceUpdate = DateTime.fromMillisecondsSinceEpoch(0);

  String t(String key) =>
      kStrings[language]?[key] ?? kStrings['en']![key] ?? key;

  /// Public UI refresh for platform callbacks (mux progress).
  void refreshUi() => notifyListeners();

  int get activeCount =>
      items.where((i) => i.status == DlStatus.downloading).length;
  double get totalSpeed => items
      .where((i) => i.status == DlStatus.downloading)
      .fold(0.0, (a, i) => a + i.speedBps);
  int get totalDownloaded => items.fold(0, (a, i) => a + i.downloadedBytes);

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    connections = _prefs!.getInt('connections') ?? 6;
    // One-time v1.5.1 speed bump: installs that still carry the old
    // default of 4 get raised to 6 once; the user can lower it after
    // and that choice then sticks.
    if (!(_prefs!.getBool('connectionsV151') ?? false)) {
      if (connections < 6) connections = 6;
      await _prefs!.setInt('connections', connections);
      await _prefs!.setBool('connectionsV151', true);
    }
    maxConcurrent = _prefs!.getInt('maxConcurrent') ?? 2;
    limiter.limitKBs = _prefs!.getInt('speedLimitKBs') ?? 0;
    language = _prefs!.getString('language') ?? 'en';
    wifiOnly = _prefs!.getBool('wifiOnly') ?? false;
    parallelSegments = _prefs!.getBool('parallelSegments') ?? false;
    folderName = _prefs!.getString('folderName') ?? 'SSDM';
    // Restore the captured YouTube session (never logged).
    VideoSession.youtubeCookies = _prefs!.getString('ytCookies');
    VideoSession.visitorData = _prefs!.getString('ytVisitorData');
    VideoSession.onChanged = () {
      final p = _prefs;
      if (p == null) return;
      final cookies = VideoSession.youtubeCookies;
      if (cookies == null) {
        p.remove('ytCookies');
      } else {
        p.setString('ytCookies', cookies);
      }
      final visitor = VideoSession.visitorData;
      if (visitor == null) {
        p.remove('ytVisitorData');
      } else {
        p.setString('ytVisitorData', visitor);
      }
      notifyListeners();
    };
    themeMode = switch (_prefs!.getString('theme')) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
    final raw = _prefs!.getString('downloads');
    if (raw != null) {
      try {
        for (final e in jsonDecode(raw) as List) {
          items.add(DownloadItem.fromJson(e as Map<String, dynamic>));
        }
      } catch (_) {}
    }
    Directory? base;
    try {
      base = await getExternalStorageDirectory();
    } catch (_) {}
    base ??= await getApplicationDocumentsDirectory();
    saveDir = Directory('${base.path}/$folderName');
    await saveDir!.create(recursive: true);
    // Reconcile an interrupted publish (process killed while copying a
    // completed file to Download/SSDM): the download itself finished,
    // so the item is Completed with the app-dir copy kept; the
    // migration below retries publishing. Never re-download it.
    for (final item in items) {
      if (item.phase != 'publishing') continue;
      item.phase = null;
      final local = item.localFilePath;
      final bytes = local == null ? 0 : await safeFileLength(File(local));
      if (bytes > 0 && !item.isPublished) {
        item.status = DlStatus.completed;
        item.finalBytes = bytes;
        item.totalBytes = bytes;
        item.localPath = local;
        // publishError stays null: interrupted != failed, so the
        // automatic migration below retries it on this start.
        item.publishError = null;
      }
    }
    // Platform progress callbacks (mux + publish) live on the manager
    // so they work even before/without the Downloads page.
    systemChannel.setMethodCallHandler(_handleSystemCall);
    _uiTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      var any = false;
      for (final i in items) {
        if (i.status == DlStatus.downloading) {
          i.tickSpeed();
          any = true;
        }
      }
      if (any) notifyListeners();
      _syncDownloadService();
      if (wifiBlocked) _pump();
    });
    notifyListeners();
    // One-time migration, in the background (never blocks startup):
    // completed files from before v1.5.2 still sit in the app folder,
    // invisible to other apps. Publish them one at a time; already
    // published items are skipped, failures keep the app-dir copy and
    // stay retryable from the tile / Settings. Only untried items run
    // automatically, so a file that failed for lack of space is not
    // re-copied (and re-failed) on every app start.
    unawaited(publishAllCompleted(onlyUntried: true));
  }

  /// Native -> Dart progress callbacks: mux percent and publish
  /// percent, both keyed by item id.
  Future<void> _handleSystemCall(MethodCall call) async {
    final args = call.arguments as Map?;
    final id = args?['id']?.toString();
    final percent = (args?['percent'] as num?)?.toInt();
    if (id == null || percent == null) return;
    for (final item in items) {
      if (item.id != id) continue;
      if (call.method == 'muxProgress' && item.phase == 'merging') {
        item.mergePercent = percent.clamp(0, 100);
        notifyListeners();
      } else if (call.method == 'publishProgress' && item.publishing) {
        item.publishPercent = percent.clamp(0, 100);
        notifyListeners();
      }
      break;
    }
  }

  Future<void> saveSettings() async {
    final p = _prefs;
    if (p == null) return;
    await p.setInt('connections', connections);
    await p.setInt('maxConcurrent', maxConcurrent);
    await p.setInt('speedLimitKBs', limiter.limitKBs);
    await p.setString('language', language);
    await p.setString('theme', themeMode.name);
    await p.setBool('wifiOnly', wifiOnly);
    await p.setBool('parallelSegments', parallelSegments);
    await p.setString('folderName', folderName);
    notifyListeners();
  }

  /// Read YouTube cookies from the in-app browser's WebView store and,
  /// when they carry a signed-in session, save them for the extractor /
  /// engine. Called after youtube.com/google.com pages finish loading.
  Future<void> captureYouTubeCookies() async {
    try {
      final cookies = await systemChannel.invokeMethod<String>('getCookies', {
        'url': 'https://www.youtube.com',
      });
      if (isYouTubeLoggedInCookies(cookies)) {
        VideoSession.setCookies(cookies);
      }
    } catch (_) {
      // Platform without the method: login capture simply unavailable.
    }
  }

  void clearYouTubeLogin() {
    VideoSession.clear();
    notifyListeners();
  }

  void openYouTubeLogin() {
    requestedTab = 1;
    pendingBrowserUrl = 'https://www.youtube.com';
    notifyListeners();
  }

  void persist() {
    _persistTimer?.cancel();
    _persistTimer = Timer(const Duration(milliseconds: 800), () {
      _prefs?.setString(
        'downloads',
        jsonEncode(items.map((i) => i.toJson()).toList()),
      );
    });
  }

  /// Immediate persist for state that must survive a crash right now
  /// (published URI recorded before the app-dir copy is deleted, so a
  /// restart never publishes a second copy).
  Future<void> persistNow() async {
    _persistTimer?.cancel();
    await _prefs?.setString(
      'downloads',
      jsonEncode(items.map((i) => i.toJson()).toList()),
    );
  }

  bool isDuplicate(String url) => items.any((i) => i.url == url);

  // -----------------------------------------------------------------------
  // Publishing completed files to public Download/SSDM (v1.5.2)
  // -----------------------------------------------------------------------

  bool _publishingAll = false;
  int publishAllDone = 0;
  int publishAllTotal = 0;
  bool get publishingAll => _publishingAll;

  /// Completed items whose file is not in public storage yet.
  List<DownloadItem> get unpublishedCompleted =>
      items.where((i) => i.needsPublishing).toList();

  /// Copy [item]'s completed file into public Download/SSDM via
  /// MediaStore (native stream copy, progress callbacks, IS_PENDING
  /// flow on API 29+), so every app/gallery/player can see and play
  /// it. Never throws and never loses the file: on any failure the
  /// app-dir copy stays, the item stays Completed, and [publishError]
  /// carries the exact reason for the tile/Properties note. On a
  /// verified success the published URI/path are persisted first and
  /// only then is the app-dir copy deleted (no double storage).
  /// Returns true when the file is published (or already was).
  Future<bool> publishCompleted(DownloadItem item) async {
    if (item.isPublished) return true;
    if (item.publishing) return false;
    final source = item.localFilePath;
    if (source == null || source.isEmpty) {
      // Keep an existing explanation (e.g. deleted outside SSDM).
      item.publishError ??= 'Completed file path is missing.';
      persist();
      notifyListeners();
      return false;
    }
    final sourceFile = File(source);
    final sourceBytes = await safeFileLength(sourceFile);
    if (sourceBytes <= 0) {
      item.publishError = 'Completed file is missing from the app folder.';
      persist();
      notifyListeners();
      return false;
    }
    item.publishing = true;
    item.phase = 'publishing';
    item.publishPercent = 0;
    item.publishError = null;
    item.localPath = source;
    persist();
    notifyListeners();
    _syncDownloadService();
    try {
      // Publish under the final file's real name (it may carry a
      // " (1)" de-duplication suffix item.fileName does not).
      final publishName = source.split('/').last;
      final plan = publishPlanForFile(publishName);
      final result = parsePublishResult(
        await systemChannel.invokeMethod<Object>('publishToDownloads', {
          'id': item.id,
          'path': source,
          'fileName': publishName,
          'mimeType': plan.mimeType,
          'relativePath': plan.relativePath,
        }),
      );
      if (!result.success) {
        item.publishError = result.error ?? 'Publish failed';
        return false;
      }
      if (result.sizeBytes > 0 && result.sizeBytes != sourceBytes) {
        // Native verifies the copied byte count too; belt and braces:
        // a short public copy must not replace the good app-dir file.
        item.publishError =
            'Saved copy is incomplete (${formatBytes(result.sizeBytes)} '
            'of ${formatBytes(sourceBytes)}).';
        try {
          await systemChannel.invokeMethod<bool>('deletePublished', {
            'uri': result.uri,
          });
        } catch (_) {}
        return false;
      }
      item.publishedUri = result.uri;
      item.publishedPath = result.displayPath ?? publicDisplayPath(publishName);
      item.savePath = item.publishedPath;
      item.publishError = null;
      if (item.diagDetail == null) {
        item.diagDetail = kPublicRelativePath;
      }
      // Record the URI before deleting the app-dir copy: a crash in
      // between must not publish a duplicate on the next start.
      await persistNow();
      try {
        if (await sourceFile.exists()) await sourceFile.delete();
        item.localPath = null;
      } catch (_) {
        // Published copy is good; a leftover app-dir duplicate is
        // harmless and tracked by localPath for delete cleanup.
        item.localPath = source;
      }
      return true;
    } catch (e) {
      item.publishError = sanitizeDiagDetail('$e');
      return false;
    } finally {
      item.publishing = false;
      item.phase = null;
      item.publishPercent = -1;
      await persistNow();
      notifyListeners();
      _syncDownloadService();
    }
  }

  /// Publish every completed-but-unpublished file, one at a time
  /// (bounded: a folder of multi-GB movies must not copy in parallel).
  /// Runs automatically on app start for pre-v1.5.2 downloads
  /// ([onlyUntried]: skip items that already failed once, so a
  /// no-space failure is not re-copied on every start) and from
  /// Settings / resume-all on demand (all items). Returns
  /// (published, failed) counts; items whose local file is gone count
  /// as failed with a visible note.
  Future<({int published, int failed})> publishAllCompleted({
    bool onlyUntried = false,
  }) async {
    if (_publishingAll) return (published: 0, failed: 0);
    final todo = unpublishedCompleted
        .where((i) => !onlyUntried || i.publishError == null)
        .toList();
    if (todo.isEmpty) return (published: 0, failed: 0);
    _publishingAll = true;
    publishAllDone = 0;
    publishAllTotal = todo.length;
    notifyListeners();
    var published = 0;
    var failed = 0;
    try {
      for (final item in todo) {
        // The item may have been deleted while an earlier file copied.
        if (!items.contains(item) || item.isPublished) continue;
        if (await publishCompleted(item)) {
          published++;
        } else {
          failed++;
        }
        publishAllDone++;
        notifyListeners();
      }
    } finally {
      _publishingAll = false;
      publishAllDone = 0;
      publishAllTotal = 0;
      notifyListeners();
      _syncDownloadService();
    }
    return (published: published, failed: failed);
  }

  /// Open/play a completed item with the system chooser, so the user
  /// picks any player (SS Player included). An unpublished item first
  /// retries publishing (tap-to-retry); if that still fails, the
  /// app-dir file is opened directly so playback is never blocked.
  /// Returns false only when nothing could be opened.
  Future<bool> openItem(DownloadItem item) async {
    if (item.status == DlStatus.completed &&
        !item.isPublished &&
        !item.publishing) {
      await publishCompleted(item);
    }
    if (item.isPublished) {
      var exists = true;
      try {
        exists = await systemChannel.invokeMethod<bool>('publishedExists', {
              'uri': item.publishedUri,
            }) ??
            true;
      } catch (_) {}
      if (!exists) {
        // Deleted outside SSDM (gallery/file manager): say so plainly
        // instead of opening a dead URI forever.
        item.publishedUri = null;
        item.publishedPath = null;
        item.publishError =
            'File was deleted outside SSDM (from Download/SSDM). '
            'Download it again to restore it.';
        item.savePath = item.localPath;
        await persistNow();
        notifyListeners();
        return false;
      }
      try {
        final opened = await systemChannel.invokeMethod<bool>(
          'openPublished',
          {
            'uri': item.publishedUri,
            'mimeType': mimeTypeForFile(
              item.publishedPath ?? item.fileName,
            ),
            'title': item.fileName,
          },
        );
        if (opened == true) return true;
      } catch (_) {}
      // Fall through to the app-dir copy if one still exists.
    }
    final local = item.localFilePath;
    if (local != null && await File(local).exists()) {
      final result = await OpenFilex.open(local);
      return result.type == ResultType.done;
    }
    return false;
  }

  /// Hard timeout: a run that receives ZERO bytes in 30 s (playlist,
  /// probe, segment or audio stage — any mode) fails visibly and stays
  /// resumable instead of hanging at 0 B / 0 B/s. The v1.4.3 watchdog
  /// only started after the playlist was fetched, so a stall in the
  /// playlist/probe stage was never rescued. Re-armed when parallel HLS
  /// falls back to sequential, giving that attempt its own window.
  void _armZeroByteWatchdog(DownloadItem item) {
    _zeroByteTimers.remove(item.id)?.cancel();
    _zeroByteTimers[item.id] = Timer(const Duration(seconds: 30), () {
      if (item.status != DlStatus.downloading ||
          item.pauseRequested ||
          item.bytesReceivedThisRun > 0 ||
          item.phase == 'merging' ||
          item.publishing) {
        return;
      }
      item.stallTimeoutRequested = true;
      item.error = stallErrorMessage(
        detail: item.diagDetail,
        loggedIn: VideoSession.isLoggedIn,
      );
      try {
        item.activeClient?.close(force: true);
      } catch (_) {}
      persist();
      notifyListeners();
    });
  }

  void _cancelZeroByteWatchdog(DownloadItem item) {
    _zeroByteTimers.remove(item.id)?.cancel();
  }

  /// A stage made progress (playlist/probe fetched, URL refreshed) but no
  /// media bytes yet: give the next stage its own zero-byte window
  /// instead of letting the connecting-stage time eat it. Bounded by the
  /// retry/refresh caps at each stage.
  void _rearmWatchdogIfNoBytes(DownloadItem item) {
    if (item.status == DlStatus.downloading &&
        !item.pauseRequested &&
        item.bytesReceivedThisRun == 0 &&
        !item.stallTimeoutRequested) {
      _armZeroByteWatchdog(item);
    }
  }

  /// Update the persisted diagnostic line at a stage transition/failure.
  void _diag(
    DownloadItem item,
    String stage, {
    String? detail,
    int? retries,
    int? refreshes,
  }) {
    item.diagStage = stage;
    // A mux failure detail ("mux …") survives the audio re-download
    // retry: playlist/downloading stage transitions clear the detail,
    // which hid the exact merge error in the v1.4.7 screenshot. Only a
    // new non-empty detail (or success/completion) replaces it.
    final keepMuxDetail = detail != null &&
        detail.isEmpty &&
        (item.diagDetail?.startsWith('mux ') ?? false);
    if (detail != null && !keepMuxDetail) {
      item.diagDetail = detail.isEmpty ? null : detail;
    }
    if (retries != null) item.diagRetries = retries;
    if (refreshes != null) item.diagRefreshes = refreshes;
    persist();
    notifyListeners();
  }

  /// Record received bytes: ends the Connecting phase on first data.
  void _noteBytesReceived(DownloadItem item, int bytes) {
    if (bytes <= 0) return;
    final firstBytes = item.bytesReceivedThisRun == 0;
    item.bytesReceivedThisRun += bytes;
    if (item.phase == 'connecting') {
      item.phase = null;
      notifyListeners();
    }
    if (firstBytes) _diag(item, 'downloading', detail: '');
  }

  void _throwIfStalled(DownloadItem item) {
    if (item.stallTimeoutRequested) throw const _NoBytesTimeout();
    if (item.pauseRequested) throw const _Paused();
  }

  DownloadItem add(
    String url, {
    String? fileName,
    String? audioUrl,
    int? audioBytes,
    String? sourceUrl,
    int? formatHeight,
    int? formatFps,
    bool isHls = false,
    int estimatedBytes = 0,
    int formatBitrate = 0,
    String? extractorSource,
  }) {
    final item = DownloadItem(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      url: url,
      fileName: sanitizeFileName(fileName ?? fileNameFromUrl(url)),
      // Estimated total up front so progress/storage checks work before
      // the probe / first HLS segments refine it.
      totalBytes: estimatedBytes > 0 ? estimatedBytes : -1,
      createdAt: DateTime.now().millisecondsSinceEpoch,
      connections: connections,
      dirPath: saveDir?.path,
      audioUrl: audioUrl,
      audioBytes: audioBytes ?? 0,
      sourceUrl: sourceUrl,
      formatHeight: formatHeight,
      formatFps: formatFps,
      isHls: isHls,
      estimatedBytes: estimatedBytes,
      formatBitrate: formatBitrate,
      extractorSource: (extractorSource == null || extractorSource.isEmpty)
          ? null
          : extractorSource,
      urlFetchedAt: DateTime.now().millisecondsSinceEpoch,
      diagStage: 'queued',
    );
    items.insert(0, item);
    persist();
    notifyListeners();
    _pump();
    return item;
  }

  /// Keep the Android foreground service in step with active downloads so
  /// multi-GB downloads are not killed when the app is backgrounded (the
  /// service also holds a partial wake lock). Starts on the first active
  /// download, updates the notification at most every ~2 s, stops when no
  /// download is active. Fire-and-forget; failures never affect downloads.
  void _syncDownloadService() {
    // Publishing a multi-GB file to Download/SSDM is also long-running
    // work the foreground service must protect from being killed.
    final active = items
        .where((i) => i.status == DlStatus.downloading || i.publishing)
        .toList();
    if (active.isEmpty) {
      if (_serviceRunning) {
        _serviceRunning = false;
        systemChannel
            .invokeMethod<bool>('stopDownloadService')
            .catchError((_) => false);
      }
      return;
    }
    final now = DateTime.now();
    final first = active.first;
    final percent = first.publishing && first.publishPercent >= 0
        ? first.publishPercent
        : first.totalBytes > 0
            ? (first.progress * 100).round().clamp(0, 100)
            : -1;
    final label =
        active.length == 1 ? first.fileName : '${active.length} downloads';
    final text = first.publishing && active.length == 1
        ? '$label • ${t('publishing')}'
            '${percent >= 0 ? ' $percent%' : ''}'
        : '$label • ${formatSpeed(totalSpeed)}'
            '${percent >= 0 ? ' • $percent%' : ''}';
    if (!_serviceRunning) {
      _serviceRunning = true;
      _lastServiceUpdate = now;
      () async {
        try {
          if (!_notifPermissionRequested) {
            _notifPermissionRequested = true;
            await systemChannel.invokeMethod<bool>(
              'requestNotificationPermission',
            );
          }
          await systemChannel.invokeMethod<bool>('startDownloadService', {
            'text': text,
            'percent': percent,
          });
        } catch (_) {
          _serviceRunning = false;
        }
      }();
    } else if (now.difference(_lastServiceUpdate).inMilliseconds >= 2000) {
      _lastServiceUpdate = now;
      systemChannel.invokeMethod<bool>('updateDownloadService', {
        'text': text,
        'percent': percent,
      }).catchError((_) => false);
    }
  }

  /// Fail fast when there is clearly not enough free storage, instead of
  /// dying hours into a multi-GB download (muxing briefly needs ~2.2x the
  /// final size). Skipped when the size or the free space is unknown.
  Future<void> _checkStorage(DownloadItem item) async {
    _diag(item, 'storage', detail: '');
    final total = max(item.totalBytes, item.estimatedBytes);
    final needed = neededFreeBytes(
      totalBytes: total,
      muxing: item.audioUrl != null,
      alreadyDownloaded: item.downloadedBytes,
    );
    if (needed <= 0) return;
    int? free;
    try {
      free = await systemChannel.invokeMethod<int>('freeSpaceBytes', {
        'path': item.dirPath ?? saveDir?.path ?? '',
      });
    } catch (_) {
      return; // platform without the method: never block the download
    }
    if (free == null || free <= 0) return;
    if (free < needed) {
      _diag(item, 'storage', detail: 'need ${formatBytes(needed)} free');
      throw _StorageFull(
        'Not enough storage: need about ${formatBytes(needed)} free, '
        'only ${formatBytes(free)} available. / '
        'জায়গা কম: প্রায় ${formatBytes(needed)} খালি লাগবে, '
        'আছে ${formatBytes(free)}।',
      );
    }
  }

  bool _pumping = false;
  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      if (wifiOnly && items.any((i) => i.status == DlStatus.queued)) {
        var onWifi = true;
        try {
          onWifi = await systemChannel.invokeMethod<bool>('isWifi') ?? true;
        } catch (_) {}
        wifiBlocked = !onWifi;
        if (!onWifi) {
          notifyListeners();
          return;
        }
      } else {
        wifiBlocked = false;
      }
      for (final item in items.reversed) {
        if (activeCount >= maxConcurrent) break;
        if (item.status == DlStatus.queued) {
          _run(item);
        }
      }
    } finally {
      _pumping = false;
    }
  }

  void pauseAll() {
    for (final i in items) {
      if (i.status == DlStatus.downloading || i.status == DlStatus.queued) {
        pause(i);
      }
    }
    notifyListeners();
  }

  void resumeAll() {
    // Completed-but-unpublished files retry publishing, not downloading.
    if (unpublishedCompleted.isNotEmpty) {
      unawaited(publishAllCompleted());
    }
    for (final i in items) {
      if (i.status == DlStatus.paused || i.status == DlStatus.failed) {
        i.connections = effectiveConnections(
          itemConnections: i.connections,
          currentSetting: connections,
        );
        i.pauseRequested = false;
        i.error = null;
        i.status = DlStatus.queued;
      }
    }
    persist();
    notifyListeners();
    _pump();
  }

  void pause(DownloadItem item) {
    if (item.publishing) return; // local copy: let it finish
    item.pauseRequested = true;
    item.activeClient?.close(force: true);
    if (item.status == DlStatus.queued) {
      item.status = DlStatus.paused;
      persist();
      notifyListeners();
      _syncDownloadService();
    }
  }

  void resume(DownloadItem item) {
    if (item.publishing) return;
    if (item.status == DlStatus.completed) {
      // Resume on a completed item = retry saving to Downloads;
      // never re-download a finished file.
      if (!item.isPublished) unawaited(publishCompleted(item));
      return;
    }
    item.connections = effectiveConnections(
      itemConnections: item.connections,
      currentSetting: connections,
    );
    item.pauseRequested = false;
    item.error = null;
    item.phase = null;
    item.diagStage = 'queued';
    item.diagDetail = null;
    item.diagRetries = 0;
    item.diagRefreshes = 0;
    item.totalBytes = initialTotalBytes(
      totalBytes: item.totalBytes,
      estimatedBytes: item.estimatedBytes,
    );
    item.status = DlStatus.queued;
    persist();
    notifyListeners();
    _pump();
  }

  Future<void> restart(DownloadItem item) async {
    if (item.publishing) return;
    pause(item);
    await Future.delayed(const Duration(milliseconds: 300));
    final part = _partFile(item);
    if (await part.exists()) await part.delete();
    final audio = _audioPartFile(item);
    if (await audio.exists()) await audio.delete();
    await _deleteHlsSegDirs(item);
    item.segments = [];
    item.totalBytes = item.estimatedBytes > 0 ? item.estimatedBytes : -1;
    item.videoBytes = -1;
    item.audioDownloaded = 0;
    item.hlsSegDone = 0;
    item.hlsAudioSegDone = 0;
    item.savePath = null;
    // The old published file stays in Download/SSDM (restart never
    // deleted the old final file either); the fresh download publishes
    // as a new copy and MediaStore de-duplicates the name.
    item.publishedUri = null;
    item.publishedPath = null;
    item.localPath = null;
    item.publishError = null;
    item.finalBytes = 0;
    item.phase = null;
    item.status = DlStatus.paused; // so resume() re-queues, not publishes
    resume(item);
  }

  Future<void> delete(DownloadItem item, {bool deleteFile = false}) async {
    if (item.publishing) return; // wait for the copy to land first
    pause(item);
    item.hlsSegDone = 0;
    item.hlsAudioSegDone = 0;
    items.remove(item);
    final part = _partFile(item);
    if (await part.exists()) await part.delete();
    final audio = _audioPartFile(item);
    if (await audio.exists()) await audio.delete();
    await _deleteHlsSegDirs(item);
    if (deleteFile) {
      // Published copy: delete through MediaStore (the owner app may
      // delete its own row without extra permission). Without
      // deleteFile the public file stays in Download/SSDM, playable
      // from every app, exactly like a file-manager download.
      if (item.isPublished) {
        try {
          await systemChannel.invokeMethod<bool>('deletePublished', {
            'uri': item.publishedUri,
          });
        } catch (_) {}
      }
      final local = item.localFilePath;
      if (local != null) {
        final f = File(local);
        if (await f.exists()) await f.delete();
      }
    }
    persist();
    notifyListeners();
    _pump();
  }

  File _partFile(DownloadItem item) =>
      File('${item.dirPath ?? saveDir!.path}/${item.fileName}.ssdm.part');

  File _audioPartFile(DownloadItem item) =>
      File('${_partFile(item).path}.audio');

  Directory _hlsSegDir(
    DownloadItem item, {
    required bool audioStream,
  }) =>
      Directory(
        '${audioStream ? _audioPartFile(item).path : _partFile(item).path}.segs',
      );

  Future<void> _deleteHlsSegDirs(DownloadItem item) async {
    for (final audio in [false, true]) {
      final dir = _hlsSegDir(item, audioStream: audio);
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<String> _uniqueFinalPath(String fileName, [String? dir]) async {
    final base = dir ?? saveDir!.path;
    var candidate = '$base/$fileName';
    if (!await File(candidate).exists()) return candidate;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final ext = dot > 0 ? fileName.substring(dot) : '';
    for (var i = 1;; i++) {
      candidate = '$base/$stem ($i)$ext';
      if (!await File(candidate).exists()) return candidate;
    }
  }

  /// Attach the captured YouTube session cookies to googlevideo /
  /// manifest / youtube requests ONLY when [item] opted into cookie mode
  /// after an unauthenticated 403. Default is no cookies: downloads must
  /// work without login, and stale saved cookies can themselves cause
  /// 403/LOGIN_REQUIRED failures.
  void _applySessionHeaders(
    HttpClientRequest req,
    String url, {
    DownloadItem? item,
  }) {
    // ALWAYS identity encoding, cookies or not: this client runs with
    // autoUncompress=false (exact media byte counts), so without an
    // explicit Accept-Encoding the server may answer playlist (and even
    // segment) requests with brotli/gzip bytes Dart cannot UTF-8 decode
    // or count — the v1.4.5 playlist-audio FormatException at 0 B.
    applyIdentityEncoding(req);
    if (item != null && !item.useCookiesForMedia) return;
    final cookies = VideoSession.youtubeCookies;
    if (cookies == null) return;
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    if (host.contains('googlevideo.com') ||
        host.contains('youtube.com') ||
        host.contains('youtu.be')) {
      req.headers.set('Cookie', cookies);
    }
  }

  /// On a 403/410, toggle cookie mode ONCE and retry the same URL before
  /// refreshing it: without-cookies -> with saved cookies (optional
  /// enhancement), or with-cookies -> without (stale cookies causing the
  /// refusal). Returns true when the caller should retry immediately.
  bool _toggleCookieMode(DownloadItem item) {
    if (item.cookieModeToggled) return false;
    if (!item.useCookiesForMedia && !VideoSession.isLoggedIn) return false;
    item.cookieModeToggled = true;
    item.useCookiesForMedia = !item.useCookiesForMedia;
    _diag(
      item,
      item.diagStage ?? 'connecting',
      detail: item.useCookiesForMedia
          ? 'HTTP 403, retry with cookies'
          : 'HTTP 403, retry without cookies',
    );
    return true;
  }

  HttpClient _newClient(DownloadItem item) {
    final host = Uri.tryParse(item.url)?.host.toLowerCase() ?? '';
    final c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      // Keep connections warm for parallel segment fetches: one client for
      // the whole download, enough per-host sockets. autoUncompress stays
      // off for exact media byte counts; every request instead carries
      // Accept-Encoding: identity (see _applySessionHeaders) so playlists
      // and segments are never compressed, and playlist text goes through
      // readTextBody, which also undoes gzip/deflate if a server ignores
      // the identity request.
      ..maxConnectionsPerHost = 16
      ..idleTimeout = const Duration(seconds: 60)
      ..autoUncompress = false
      // googlevideo URLs are issued for a YouTube client; matching its user
      // agent avoids 403s on the media requests. HLS playlists/segments come
      // from the VISIONOS client (tried first for manifests), direct URLs
      // from the Android client.
      ..userAgent = item.isHls
          ? 'com.google.visionos.youtube/1.02 (RealityDevice14,1; U; CPU '
              'visionOS 2_0 like Mac OS X;)'
          : host.contains('googlevideo.com')
              ? 'com.google.android.youtube/20.10.38 (Linux; U; Android 15) gzip'
              : 'SSDM/1.0 (Android)';
    item.activeClient = c;
    return c;
  }

  /// googlevideo URLs carry a per-URL byte budget: after ~24-32 MB they
  /// start returning HTTP 403 even for sequential range chunks. The fix is
  /// to re-fetch a FRESH media URL for the same video/format from the
  /// original page URL and continue from the current position.
  final Map<String, Future<bool>> _refreshInFlight = {};

  /// Refresh the media URL from the source page. Concurrent video+audio
  /// refreshes for the same stream share one extraction. The extraction
  /// is time-boxed to 20 s (well under the 30 s zero-byte watchdog) and
  /// runs unauthenticated first; its real failure (LOGIN_REQUIRED,
  /// HTTP 403, timeout) lands in the diagnostic line instead of being
  /// swallowed behind a generic no-data error.
  Future<bool> _refreshYouTubeUrl(
    DownloadItem item, {
    bool audio = false,
  }) {
    final key = '${item.id}:${audio ? 'audio' : 'video'}';
    return _refreshInFlight.putIfAbsent(key, () async {
      try {
        return await _refreshYouTubeUrlInner(item, audio: audio);
      } finally {
        _refreshInFlight.remove(key);
      }
    });
  }

  Future<bool> _refreshYouTubeUrlInner(
    DownloadItem item, {
    bool audio = false,
  }) async {
    final source = item.sourceUrl;
    if (source == null || !isYouTubeUrl(source)) return false;
    if (item.stallTimeoutRequested || item.pauseRequested) return false;
    _diag(item, audio ? 'refresh-audio' : 'refresh', detail: '');
    try {
      final info = await fetchYouTube(
        source,
        budget: const Duration(seconds: 20),
      );
      // The zero-byte watchdog may have fired while extraction ran; do
      // not mutate a failed item or keep retry loops alive.
      if (item.stallTimeoutRequested || item.pauseRequested) return false;
      if (audio || (item.isHls && item.formatHeight == null)) {
        // Paired-audio refresh, or an audio-only HLS item (its main stream
        // is the audio playlist, matched as the best audio format).
        final matched = matchFormat(info.formats, audioOnly: true);
        if (matched == null) {
          _diag(item, 'refresh', detail: 'no matching audio format');
          return false;
        }
        if (audio) {
          item.audioUrl = matched.url;
          if (matched.sizeBytes != null && matched.sizeBytes! > 0) {
            item.audioBytes = matched.sizeBytes!;
          }
        } else {
          item.url = matched.url;
        }
      } else {
        final matched = matchFormat(
          info.formats,
          height: item.formatHeight,
          fps: item.formatFps,
          audioOnly: false,
        );
        if (matched == null) {
          _diag(item, 'refresh', detail: 'no matching format');
          return false;
        }
        item.url = matched.url;
        if (matched.audioUrl != null) item.audioUrl = matched.audioUrl;
      }
      item.extractorSource =
          info.extractor.isEmpty ? item.extractorSource : info.extractor;
      item.urlFetchedAt = DateTime.now().millisecondsSinceEpoch;
      // Fresh URL, still no media bytes: next stage gets its own window.
      _rearmWatchdogIfNoBytes(item);
      persist();
      return true;
    } catch (e) {
      _diag(
        item,
        audio ? 'refresh-audio' : 'refresh',
        detail: diagDetailForError(e),
      );
      return false;
    }
  }

  /// Probe size / range support / filename. Returns acceptRanges.
  Future<bool> _probe(
    DownloadItem item,
    HttpClient client, {
    bool retried = false,
  }) async {
    _throwIfStalled(item);
    _diag(item, 'probe', detail: '');
    final req = await client
        .getUrl(Uri.parse(item.url))
        .timeout(const Duration(seconds: 15));
    _applySessionHeaders(req, item.url, item: item);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
    final resp = await req.close().timeout(const Duration(seconds: 15));
    final disposition = resp.headers.value('content-disposition') ?? '';
    final fnMatch = RegExp(r'''filename\*?=(?:UTF-8'')?"?([^";]+)"?''')
        .firstMatch(disposition);
    if (fnMatch != null &&
        (item.fileName == 'download.bin' || !item.fileName.contains('.'))) {
      item.fileName = sanitizeFileName(Uri.decodeComponent(fnMatch.group(1)!));
    }
    var acceptRanges = false;
    if (resp.statusCode == 206) {
      acceptRanges = true;
      final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      final total = cr.contains('/') ? cr.split('/').last : '';
      item.totalBytes = int.tryParse(total) ?? item.totalBytes;
    } else if (resp.statusCode == 200) {
      item.totalBytes = resp.contentLength;
      acceptRanges = (resp.headers.value(HttpHeaders.acceptRangesHeader) ?? '')
          .contains('bytes');
    } else {
      final code = resp.statusCode;
      await resp
          .drain<void>()
          .timeout(const Duration(seconds: 10))
          .catchError((_) {});
      _diag(item, 'probe', detail: 'HTTP $code');
      if ((code == 403 || code == 410) && !item.pauseRequested) {
        // Same URL, other cookie mode first (stale cookies can cause
        // 403s; saved cookies can also clear them — either way optional).
        if (_toggleCookieMode(item)) {
          return _probe(item, client, retried: retried);
        }
        if (!retried && await _refreshYouTubeUrl(item)) {
          return _probe(item, client, retried: true);
        }
      }
      throw HttpException('HTTP $code');
    }
    await resp
        .drain<void>()
        .timeout(const Duration(seconds: 10))
        .catchError((_) {});
    // Main stream size is the video alone; totalBytes (UI/progress) also
    // counts the paired audio stream when its size is known.
    item.videoBytes = item.totalBytes;
    if (item.audioBytes > 0 && item.totalBytes > 0) {
      item.totalBytes += item.audioBytes;
    }
    _diag(item, 'probe', detail: 'ok');
    _rearmWatchdogIfNoBytes(item);
    return acceptRanges;
  }

  Future<void> _run(DownloadItem item) async {
    item.connections = effectiveConnections(
      itemConnections: item.connections,
      currentSetting: connections,
    );
    item.status = DlStatus.downloading;
    item.pauseRequested = false;
    item.error = null;
    item.bytesReceivedThisRun = 0;
    item.stallTimeoutRequested = false;
    item.useCookiesForMedia = false;
    item.cookieModeToggled = false;
    item.diagRetries = 0;
    item.diagRefreshes = 0;
    item.totalBytes = initialTotalBytes(
      totalBytes: item.totalBytes,
      estimatedBytes: item.estimatedBytes,
    );
    // Connecting… until the first bytes of this run arrive (a resumed
    // item that already holds bytes goes straight to Downloading).
    item.phase = item.downloadedBytes > 0 ? null : 'connecting';
    _armZeroByteWatchdog(item);
    notifyListeners();
    _syncDownloadService();
    final client = _newClient(item);
    try {
      // Fail fast on storage using the estimate, before any bytes move.
      await _checkStorage(item);
      if (item.pauseRequested) throw const _Paused();
      // Resumed item with a stale/unknown-age media URL: refresh BEFORE
      // the first playlist/probe fetch, unauthenticated first, instead
      // of eating a 403 + backoff + refresh inside the connecting stage.
      if (item.sourceUrl != null &&
          isYouTubeUrl(item.sourceUrl!) &&
          urlIsStale(
            fetchedAtMs: item.urlFetchedAt,
            nowMs: DateTime.now().millisecondsSinceEpoch,
          )) {
        final refreshed = await _refreshYouTubeUrl(item);
        if (item.pauseRequested) throw const _Paused();
        if (!refreshed && isLoginWallText(item.diagDetail)) {
          // Bot-walled without login: say exactly that (login optional),
          // do not burn the watchdog on a doomed playlist fetch.
          throw VideoExtractException(
            stallErrorMessage(
              detail: item.diagDetail,
              loggedIn: VideoSession.isLoggedIn,
            ),
          );
        }
        // Other refresh failures: the stored URL may still work; the
        // playlist/probe stage will surface its own real error.
      }
      if (item.isHls) {
        await _runHls(item, client);
        return;
      }
      var acceptRanges = item.segments.isNotEmpty;
      if (item.segments.isEmpty) {
        acceptRanges = await _probe(item, client);
        if (item.pauseRequested) throw const _Paused();
        _buildSegments(item, acceptRanges);
        // Re-check with the exact probed size before preallocating.
        await _checkStorage(item);
        if (item.pauseRequested) throw const _Paused();
      }
      if (item.videoBytes <= 0 && item.totalBytes > 0) {
        // Resumed item from before videoBytes existed.
        item.videoBytes = item.totalBytes - item.audioBytes;
      }
      if (needsSequentialChunks(item.url) &&
          item.segments.length > 1 &&
          item.videoBytes > 0) {
        // Item created by an older version with parallel segments: those
        // hosts 403 parallel ranges, so collapse to one segment keeping the
        // contiguous prefix already downloaded; the rest re-downloads
        // sequentially.
        final first = item.segments.first;
        final prefix = first.start == 0 ? first.downloaded : 0;
        item.segments = [Segment(0, item.videoBytes - 1, prefix)];
      }
      final part = _partFile(item);
      if (!await part.exists()) await part.create(recursive: true);
      if (item.videoBytes > 0) {
        final raf = await part.open(mode: FileMode.append);
        if (await raf.length() < item.videoBytes) {
          await raf.truncate(item.videoBytes);
        }
        await raf.close();
      }
      persist();
      await Future.wait(
        item.segments
            .where((s) => !s.done)
            .map((s) => _runSegment(item, client, s, acceptRanges)),
      );
      if (item.pauseRequested) throw const _Paused();
      // Verify main-stream size when known (segments exclude paired audio).
      final segmentBytes = item.segments.fold(0, (a, s) => a + s.downloaded);
      if (item.videoBytes > 0 && segmentBytes < item.videoBytes) {
        throw const HttpException('Download incomplete');
      }
      final finalPath = await _uniqueFinalPath(item.fileName, item.dirPath);
      if (item.audioUrl != null) {
        await _downloadAudio(item, client);
        if (item.pauseRequested) throw const _Paused();
        await _muxOrFail(
          item,
          part,
          finalPath,
          redownloadAudio: () => _downloadAudio(item, client),
        );
      } else {
        await _renameOrCopy(part, finalPath);
      }
      await _finishCompleted(item, finalPath);
    } on _Paused {
      item.status = DlStatus.paused;
      item.phase = null;
      item.speedBps = 0;
    } catch (e) {
      item.phase = null;
      if (item.pauseRequested) {
        item.status = DlStatus.paused;
      } else if (item.stallTimeoutRequested) {
        item.status = DlStatus.failed;
        item.error = stallErrorMessage(
          detail: item.diagDetail,
          loggedIn: VideoSession.isLoggedIn,
        );
      } else {
        item.status = DlStatus.failed;
        item.error = '$e';
        if (item.diagDetail == null) {
          item.diagDetail = diagDetailForError(e);
        }
      }
      item.speedBps = 0;
    } finally {
      _cancelZeroByteWatchdog(item);
      if (item.phase == 'connecting') item.phase = null;
      client.close(force: true);
      item.activeClient = null;
      persist();
      notifyListeners();
      _syncDownloadService();
      _pump();
    }
  }

  /// Rename [from] to [toPath], falling back to copy+delete (e.g. across
  /// filesystems). No-op when [from] is gone but a non-empty final file
  /// already exists (mux output / earlier finalize).
  Future<void> _renameOrCopy(File from, String toPath) async {
    if (!await from.exists()) {
      if (await safeFileLength(File(toPath)) > 0) return;
      throw PathNotFoundException(from.path, const OSError(), 'Part missing');
    }
    final out = File(toPath);
    if (await out.exists()) await out.delete();
    try {
      await from.rename(toPath);
    } catch (_) {
      await from.copy(toPath);
      if (await from.exists()) await from.delete();
    }
  }

  /// Mark [item] completed at [finalPath]; totals come from the actual
  /// final file when it exists, else the known downloaded total, so the
  /// UI lands exactly on 100% and a missing part can never fail finalize.
  Future<void> _finishCompleted(DownloadItem item, String finalPath) async {
    final known = item.downloadedBytes;
    item.finalBytes = chooseFinalBytes(
      actualBytes: await safeFileLength(File(finalPath)),
      knownBytes: known,
    );
    if (item.finalBytes > 0) item.totalBytes = item.finalBytes;
    item.savePath = finalPath;
    item.localPath = finalPath;
    item.phase = null;
    item.error = null;
    item.diagStage = 'done';
    // Keep the verified-audio proof ("audio N samples/Ts RHz") on the
    // diagnostic line; clear any stale error detail.
    if (!(item.diagDetail?.startsWith('audio ') ?? false)) {
      item.diagDetail = null;
    }
    item.speedBps = 0;
    // Publish to public Download/SSDM before showing Completed, with
    // the visible "Saving to Downloads… N%" phase (a 6 GB copy takes
    // a while and must not look stuck at 100%). Publishing never
    // fails the download: on error the app-dir file stays, the item
    // still completes, and publishError explains + retries on tap.
    // Status stays downloading during the copy so the foreground
    // service keeps protecting the process.
    await persistNow();
    notifyListeners();
    await publishCompleted(item);
    item.phase = null;
    item.status = DlStatus.completed;
    await persistNow();
    notifyListeners();
    onItemCompleted?.call(item);
  }

  /// Mux part (video) + '<part>.audio' into [finalPath] via the platform
  /// MediaMuxer (streams samples through a large buffer, never loads the
  /// file in memory — safe for multi-GB downloads, but rewriting ~1 GB
  /// still takes a while, hence the visible 'merging' phase).
  ///
  /// The output must be verified to contain audio. If muxing fails or the
  /// output has no audio track/samples, the audio part is re-downloaded
  /// once and muxing retried; if it still fails this throws, leaving the
  /// parts on disk and the item Failed/resumable — it must NEVER silently
  /// complete a video-only file when audio was expected (the v1.4.1
  /// "completed but no sound" bug: the mux error was swallowed, the
  /// video-only fallback renamed the part, and the error note was hidden
  /// behind the Completed status).
  /// Ordered part files for one mux input stream: the concatenated
  /// part file, or (paired-audio HLS, concat skipped) the prefix part
  /// file when it holds bytes plus the segment files in index order.
  /// The platform muxer reads them as one virtual stream.
  Future<List<String>> _muxPartPaths(
    DownloadItem item, {
    required bool audioStream,
  }) async {
    final part = audioStream ? _audioPartFile(item) : _partFile(item);
    final segDir = _hlsSegDir(item, audioStream: audioStream);
    final segs = <int, String>{};
    if (await segDir.exists()) {
      await for (final e in segDir.list()) {
        if (e is File) {
          final idx = hlsSegmentIndex(e.path.split('/').last);
          if (idx != null) segs[idx] = e.path;
        }
      }
    }
    if (segs.isEmpty) return [part.path];
    final indices = segs.keys.toList()..sort();
    return [
      if (await safeFileLength(part) > 0) part.path,
      for (final i in indices) segs[i]!,
    ];
  }

  Future<int> _partsTotalBytes(List<String> paths) async {
    var total = 0;
    for (final path in paths) {
      total += await safeFileLength(File(path));
    }
    return total;
  }

  Future<void> _deleteMuxParts(DownloadItem item) async {
    for (final audioStream in [false, true]) {
      final part = audioStream ? _audioPartFile(item) : _partFile(item);
      if (await part.exists()) await part.delete();
      final segDir = _hlsSegDir(item, audioStream: audioStream);
      if (await segDir.exists()) await segDir.delete(recursive: true);
    }
  }

  Future<void> _muxOrFail(
    DownloadItem item,
    File part,
    String finalPath, {
    required Future<void> Function() redownloadAudio,
  }) async {
    final audioPart = _audioPartFile(item);
    // Already finalized (e.g. resumed after mux): output exists, parts gone.
    if (await _partsTotalBytes(
              await _muxPartPaths(item, audioStream: false),
            ) <=
            0 &&
        await safeFileLength(File(finalPath)) > 0) {
      await _deleteMuxParts(item);
      return;
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      MuxResult result;
      final videoParts = await _muxPartPaths(item, audioStream: false);
      final audioParts = await _muxPartPaths(item, audioStream: true);
      if (await _partsTotalBytes(videoParts) <= 0) {
        result = const MuxResult(success: false, error: 'Video part missing');
      } else if (await _partsTotalBytes(audioParts) <= 0) {
        result = const MuxResult(success: false, error: 'Audio part missing');
      } else {
        // Show finalize progress instead of stale 100% download progress.
        item.phase = 'merging';
        item.diagStage = 'merging';
        item.mergePercent = 0;
        item.speedBps = 0;
        persist();
        notifyListeners();
        _syncDownloadService();
        try {
          result = parseMuxResult(
            await systemChannel.invokeMethod<Object>('muxMp4', {
              'id': item.id,
              'video': part.path,
              'audio': audioPart.path,
              'videoParts': videoParts,
              'audioParts': audioParts,
              'output': finalPath,
            }),
          );
        } catch (e) {
          result = MuxResult(success: false, error: '$e');
        } finally {
          item.phase = null;
          item.mergePercent = -1;
        }
        if (result.hasAudio && await safeFileLength(File(finalPath)) > 0) {
          await _deleteMuxParts(item);
          item.error = null;
          // Audio proof stays on the diagnostic line after Completed, so
          // a screenshot shows samples/span/rate, not just "done".
          item.diagDetail = result.audioDiag;
          persist();
          notifyListeners();
          return;
        }
        if (result.success && !result.hasAudio) {
          result = MuxResult(
            success: false,
            videoSamples: result.videoSamples,
            audioSamples: result.audioSamples,
            hasAudioTrack: result.hasAudioTrack,
            videoDurationUs: result.videoDurationUs,
            audioDurationUs: result.audioDurationUs,
            firstVideoUs: result.firstVideoUs,
            firstAudioUs: result.firstAudioUs,
            error: result.error ??
                'Audio unverified: ${result.audioDiag}, '
                    'video ${(result.videoDurationUs / 1000000).round()}s, '
                    'first audio ${result.firstAudioUs}us vs video '
                    '${result.firstVideoUs}us',
          );
        }
      }
      // Failure: drop any partial/silent output, surface the reason, and
      // (once) re-download the audio part before retrying the mux. The
      // video part is kept either way so resume never re-downloads it.
      final out = File(finalPath);
      if (await out.exists()) await out.delete();
      // Detail first, and kept on the diagnostic line through the audio
      // re-download retry (see _diag), so any screenshot during or after
      // the retry names the exact mux failure. Bounded: exactly one
      // audio re-download + retry, then Failed with this same detail.
      // Include audio part size + segment count so a screenshot
      // distinguishes a truncated audio download (small part) from an
      // extractor stopping early on a full-size part.
      final audioPartBytes =
          await _partsTotalBytes(await _muxPartPaths(item, audioStream: true));
      final detail = '${cleanMuxDetail(result.error)} '
          '[audio part ${formatBytes(audioPartBytes)}, '
          '${item.hlsAudioSegDone} segs]';
      item.error = muxFailureMessage(detail, retrying: attempt == 0);
      item.diagStage = 'merging';
      item.diagDetail = 'mux ${sanitizeDiagDetail(detail)}';
      persist();
      notifyListeners();
      if (attempt == 0) {
        if (await audioPart.exists()) await audioPart.delete();
        final audioSegDir = _hlsSegDir(item, audioStream: true);
        if (await audioSegDir.exists()) {
          await audioSegDir.delete(recursive: true);
        }
        item.audioDownloaded = 0;
        if (item.isHls) {
          item.hlsAudioSegDone = 0;
          item.audioBytes = 0;
        }
        persist();
        await redownloadAudio();
        if (item.pauseRequested) throw const _Paused();
        continue;
      }
      throw HttpException(item.error!);
    }
  }

  // -------------------------------------------------------------------------
  // HLS downloads (YouTube iOS manifest)
  //
  // googlevideo direct URLs 403 after a ~24-32 MB per-URL byte budget no
  // matter the range method, and URL refresh proved unreliable on some
  // networks. HLS variant/audio playlists instead serve many small MPEG-TS
  // segments (verified 49 MB with no 403), so multi-GB videos are just many
  // segments: streamed appends (never whole segment/file in memory beyond
  // stream chunks), counters persisted per segment, playlist refresh on
  // 403/410 with backoff and NO low cap that could stop a 5-6 GB download,
  // and up to 10 attempts per segment with exponential backoff. All byte
  // counters are Dart 64-bit ints, so progress/total estimates cannot
  // overflow at these sizes.
  // -------------------------------------------------------------------------

  Future<void> _runHls(DownloadItem item, HttpClient client) async {
    final part = _partFile(item);
    if (!await part.exists()) {
      await part.create(recursive: true);
    }
    if (hlsCountersNeedReset(
      doneCount: item.hlsSegDone,
      onDiskBytes: await safeFileLength(part),
    )) {
      // Counters claim segments done but the part is missing/empty and no
      // segment files back them up: re-download instead of skipping. (If
      // segment files exist, _downloadHlsStream reconciles precisely.)
      final segDir = _hlsSegDir(item, audioStream: false);
      if (!await segDir.exists()) {
        item.hlsSegDone = 0;
        item.segments = [];
      }
    }
    final audioPart = _audioPartFile(item);
    if (!await audioPart.exists() && item.audioUrl != null) {
      // Create it now: the segment loop stats this file, and length() on
      // a missing audio part was failing downloads at 100%.
      await audioPart.create(recursive: true);
    }
    if (hlsCountersNeedReset(
      doneCount: item.hlsAudioSegDone,
      onDiskBytes: await safeFileLength(audioPart),
    )) {
      final segDir = _hlsSegDir(item, audioStream: true);
      if (!await segDir.exists()) {
        item.hlsAudioSegDone = 0;
        item.audioDownloaded = 0;
        item.audioBytes = 0;
      }
    }
    // Audio-only HLS: no paired audio and no chosen height; the main
    // playlist is the audio rendition, saved under the .m4a name.
    final audioOnly = item.audioUrl == null && item.formatHeight == null;
    persist();

    if (!audioOnly && item.audioUrl != null) {
      // Video and audio streams download concurrently (each with its own
      // parallel segment workers), then mux. This is the 1DM-style speed
      // path: neither stream waits for the other.
      final split = hlsWorkerSplit(
        parallelEnabled: parallelSegments,
        connections: item.connections,
        streamCount: 2,
      );
      await Future.wait([
        _downloadHlsStream(
          item,
          client,
          audioStream: false,
          workerCount: split[0],
          skipConcat: true,
        ),
        _downloadHlsStream(
          item,
          client,
          audioStream: true,
          workerCount: split[1],
          skipConcat: true,
        ),
      ]);
      if (item.pauseRequested) throw const _Paused();
      item.videoBytes = item.segments.fold(0, (a, s) => a + s.downloaded);
      item.audioBytes = item.audioDownloaded;
      final finalPath = await _uniqueFinalPath(item.fileName, item.dirPath);
      await _muxOrFail(
        item,
        part,
        finalPath,
        redownloadAudio: () => _downloadHlsStream(
          item,
          client,
          audioStream: true,
          skipConcat: true,
        ),
      );
      await _finishCompleted(item, finalPath);
      return;
    }
    await _downloadHlsStream(item, client, audioStream: false);
    if (item.pauseRequested) throw const _Paused();
    item.videoBytes = item.segments.fold(0, (a, s) => a + s.downloaded);
    final finalPath = await _uniqueFinalPath(item.fileName, item.dirPath);
    // No paired audio (or audio-only): the concatenated TS is the file.
    await _renameOrCopy(part, finalPath);
    await _finishCompleted(item, finalPath);
  }

  /// Fetch and parse an HLS media playlist. On 403/410 the playlist URL is
  /// refreshed from the source page and retried with backoff, without a low
  /// cap (a multi-GB download may outlive many playlist URLs); other errors
  /// retry up to 10 times with exponential backoff.
  Future<({List<String> urls, double durationSeconds, List<String?> ranges})>
      _fetchHlsPlaylist(
    DownloadItem item,
    HttpClient client, {
    required bool audioStream,
  }) async {
    var failures = 0;
    var refreshes = 0;
    final stage = audioStream ? 'playlist-audio' : 'playlist-video';
    _diag(item, stage, detail: '', retries: 0, refreshes: 0);
    while (true) {
      _throwIfStalled(item);
      final playlistUrl = audioStream ? item.audioUrl! : item.url;
      try {
        final req = await client
            .getUrl(Uri.parse(playlistUrl))
            .timeout(const Duration(seconds: 15));
        _applySessionHeaders(req, playlistUrl, item: item);
        final resp = await req.close().timeout(const Duration(seconds: 15));
        if (resp.statusCode != 200) {
          final code = resp.statusCode;
          await resp
              .drain<void>()
              .timeout(const Duration(seconds: 10))
              .catchError((_) {});
          throw HttpException('HTTP $code');
        }
        final body =
            await readTextBody(resp).timeout(const Duration(seconds: 15));
        final parsed = parseHlsSegments(body, baseUrl: playlistUrl);
        if (parsed.urls.isEmpty) {
          throw const HttpException('HLS playlist has no segments');
        }
        _diag(
          item,
          stage,
          detail: 'ok, ${parsed.urls.length} segments',
          retries: failures,
          refreshes: refreshes,
        );
        _rearmWatchdogIfNoBytes(item);
        return parsed;
      } on _Paused {
        rethrow;
      } on _NoBytesTimeout {
        rethrow;
      } catch (e) {
        _throwIfStalled(item);
        final code = e is HttpException
            ? int.tryParse(e.message.replaceAll('HTTP ', ''))
            : null;
        failures++;
        _diag(
          item,
          stage,
          detail: diagDetailForError(e),
          retries: failures,
          refreshes: refreshes,
        );
        if (code == 403 || code == 410) {
          // Same playlist URL, other cookie mode first: stale saved
          // cookies can cause 403s, and saved cookies can clear them.
          // Either way login stays optional.
          if (_toggleCookieMode(item)) continue;
          // Expired playlist: refresh and retry, backoff capped at 30 s.
          final backoffMs = min(30000, 500 << min(failures, 6));
          await Future.delayed(Duration(milliseconds: backoffMs));
          if (item.pauseRequested) throw const _Paused();
          _throwIfStalled(item);
          // Cap total failures even when refresh 'succeeds': parallel
          // workers can trigger persistent 403s and an uncapped
          // refresh-retry loop hung downloads at 0 B forever (v1.4.2).
          // While still at zero bytes the cap is much tighter, so the
          // connecting stage fails with its real error in bounded time.
          final cap = item.bytesReceivedThisRun == 0 ? 3 : 10;
          if (failures >= cap) {
            final detail = item.diagDetail;
            if (detail != null && isLoginWallText(detail)) {
              throw VideoExtractException(
                stallErrorMessage(
                  detail: detail,
                  loggedIn: VideoSession.isLoggedIn,
                ),
              );
            }
            rethrow;
          }
          refreshes++;
          final refreshed = await _refreshYouTubeUrl(item, audio: audioStream);
          _diag(item, stage, retries: failures, refreshes: refreshes);
          if (!refreshed && item.bytesReceivedThisRun == 0 && failures >= 2) {
            // Refresh itself is failing at zero bytes: surface ITS error
            // (LOGIN_REQUIRED / HTTP / timeout), not another playlist 403.
            throw VideoExtractException(
              stallErrorMessage(
                detail: item.diagDetail ?? 'HTTP $code',
                loggedIn: VideoSession.isLoggedIn,
              ),
            );
          }
          continue;
        }
        if (failures >= (item.bytesReceivedThisRun == 0 ? 3 : 10)) {
          rethrow;
        }
        final backoffMs = min(30000, 500 << min(failures, 6));
        await Future.delayed(Duration(milliseconds: backoffMs));
      }
    }
  }

  /// Download one HLS stream (video, paired audio, or audio-only main
  /// stream). Segments download in parallel by default (v1.5.0+,
  /// total cap 8, toggle 12) with watchdog + sequential fallback.
  /// Each segment lands in its own file under
  /// '<part>.segs' (renamed from .tmp only when complete, so existing
  /// segment files are resume-safe and skipped), then segments are
  /// concatenated in order into the part file with 1 MB copy buffers and
  /// the segment directory is removed. A legacy sequential part file is
  /// kept as the concatenated prefix. Playlist refresh on 403/410 is
  /// serialized across workers; stalled segments (no bytes for 30 s)
  /// time out and retry; up to 10 attempts per segment with backoff.
  /// Persist/UI updates stay throttled (persist debounces 800 ms, the UI
  /// timer ticks 500 ms), so parallel workers do not thrash either.
  Future<void> _downloadHlsStream(
    DownloadItem item,
    HttpClient client, {
    required bool audioStream,
    bool sequentialFallback = false,
    int? workerCount,
    bool skipConcat = false,
  }) async {
    final file = audioStream ? _audioPartFile(item) : _partFile(item);
    final segDir = _hlsSegDir(item, audioStream: audioStream);
    var playlist = await _fetchHlsPlaylist(
      item,
      client,
      audioStream: audioStream,
    );
    var segUrls = playlist.urls;
    var segRanges = playlist.ranges;
    if (!audioStream) {
      // Estimate the final size from bitrate x playlist duration when the
      // picker could not, and always surface a known total (exact or
      // estimated) before segments download — never an unknown total
      // while an estimate exists. Then re-check storage.
      if (item.estimatedBytes <= 0 &&
          item.formatBitrate > 0 &&
          playlist.durationSeconds > 0) {
        item.estimatedBytes =
            (item.formatBitrate * playlist.durationSeconds / 8).round();
      }
      item.totalBytes = initialTotalBytes(
        totalBytes: item.totalBytes,
        estimatedBytes: item.estimatedBytes,
      );
      persist();
      await _checkStorage(item);
      _throwIfStalled(item);
    }

    int doneCount() => audioStream ? item.hlsAudioSegDone : item.hlsSegDone;
    void setDoneCount(int v) {
      if (audioStream) {
        item.hlsAudioSegDone = v;
      } else {
        item.hlsSegDone = v;
      }
    }

    int streamBytes() => audioStream
        ? item.audioDownloaded
        : item.segments.fold(0, (a, s) => a + s.downloaded);
    void setStreamBytes(int v) {
      if (audioStream) {
        item.audioDownloaded = v;
      } else {
        // Single pseudo-segment tracks main-stream bytes for
        // downloadedBytes/progress/speed; end is effectively unbounded.
        if (item.segments.isEmpty) {
          item.segments = [Segment(0, 1 << 60, v)];
        } else {
          item.segments.first.downloaded = v;
        }
      }
    }

    // Reconcile persisted counters with what is actually on disk: a
    // concatenated prefix in the part file plus complete segment files.
    if (!await file.exists()) await file.create(recursive: true);
    final existingSegs = <int, int>{}; // index -> bytes
    if (await segDir.exists()) {
      await for (final e in segDir.list()) {
        if (e is File) {
          final idx = hlsSegmentIndex(e.path.split('/').last);
          if (idx != null && idx < segUrls.length) {
            final len = await safeFileLength(e);
            if (len > 0) existingSegs[idx] = len;
          }
        }
      }
    }
    var partBytes = await safeFileLength(file);
    if (doneCount() >= segUrls.length &&
        partBytes > 0 &&
        existingSegs.isEmpty) {
      // Already fully concatenated (e.g. resumed during mux).
      setStreamBytes(partBytes);
      persist();
      return;
    }
    var baseCount = hlsBaseSegmentCount(
      doneCount: doneCount(),
      segFileCount: existingSegs.length,
      partBytes: partBytes,
    );
    if (baseCount > segUrls.length) {
      // Playlist shrank vs recorded progress; cannot trust the parts.
      baseCount = 0;
      existingSegs.clear();
      if (await segDir.exists()) await segDir.delete(recursive: true);
      await file.writeAsBytes(const [], flush: true);
      partBytes = 0;
    }
    if (baseCount == 0 && existingSegs.isEmpty && partBytes > 0) {
      // No completed segment recorded: partial garbage, start clean.
      await file.writeAsBytes(const [], flush: true);
      partBytes = 0;
    }
    final baseBytes = baseCount > 0 ? partBytes : 0;
    var completedBytes =
        baseBytes + existingSegs.values.fold<int>(0, (a, b) => a + b);
    setDoneCount(baseCount + existingSegs.length);
    setStreamBytes(completedBytes);
    item.totalBytes = initialTotalBytes(
      totalBytes: item.totalBytes,
      estimatedBytes: item.estimatedBytes,
    );
    persist();

    void updateEstimate() {
      final done = doneCount();
      final bytes = completedBytes;
      if (done <= 0 || bytes <= 0) return;
      final avgSegBytes = bytes / done;
      final estStreamTotal =
          bytes + ((segUrls.length - done) * avgSegBytes).round();
      if (audioStream) {
        item.audioBytes = estStreamTotal;
        if (item.videoBytes > 0) {
          item.totalBytes = item.videoBytes + estStreamTotal;
        }
      } else {
        item.videoBytes = estStreamTotal;
        item.totalBytes = estStreamTotal + item.audioBytes;
      }
    }

    updateEstimate();
    final todo = <int>[
      for (var i = baseCount; i < segUrls.length; i++)
        if (!existingSegs.containsKey(i)) i,
    ];

    // Serialized playlist refresh shared by all workers.
    Future<bool>? refreshing;
    Future<bool> refreshPlaylist() {
      refreshing ??= () async {
        try {
          if (!await _refreshYouTubeUrl(item, audio: audioStream)) {
            return false;
          }
          playlist = await _fetchHlsPlaylist(
            item,
            client,
            audioStream: audioStream,
          );
          segUrls = playlist.urls;
          segRanges = playlist.ranges;
          return true;
        } finally {
          refreshing = null;
        }
      }();
      return refreshing!;
    }

    final workers = sequentialFallback
        ? 1
        : (workerCount ??
            hlsWorkerCount(
              parallelEnabled: parallelSegments,
              connections: item.connections,
            ));
    // Watchdog: PARALLEL mode (experimental toggle on) that yields zero
    // bytes in 20 s (e.g. 403-refresh loop) aborts and retries
    // sequentially. Sequential mode is covered by the 30 s zero-byte
    // hard timeout armed in _run, which also covers playlist/probe.
    var bytesReceived = 0;
    var parallelAborted = false;
    final streamStarted = DateTime.now();
    var lastByteAt = streamStarted;
    Timer? watchdog;
    if (workers > 1 && todo.isNotEmpty) {
      watchdog = Timer.periodic(const Duration(seconds: 2), (_) {
        final now = DateTime.now();
        final noBytesYet =
            bytesReceived == 0 && now.difference(streamStarted).inSeconds >= 20;
        final stalledMidStream =
            bytesReceived > 0 && now.difference(lastByteAt).inSeconds >= 30;
        if (noBytesYet || stalledMidStream) {
          parallelAborted = true;
          try {
            client.close(force: true);
          } catch (_) {}
        }
      });
    }

    Future<void> fetchSegment(int index) async {
      final tmp = File('${segDir.path}/${hlsSegmentFileName(index)}.tmp');
      final dest = File('${segDir.path}/${hlsSegmentFileName(index)}');
      var attempts = 0;
      var refreshes = 0;
      while (true) {
        _throwIfStalled(item);
        attempts++;
        var written = 0;
        try {
          final url = segUrls[index];
          if (parallelAborted) throw const _ParallelStalled();
          final req = await client
              .getUrl(Uri.parse(url))
              .timeout(const Duration(seconds: 30));
          _applySessionHeaders(req, url, item: item);
          // #EXT-X-BYTERANGE segment: fetch exactly its byte slice.
          final range = index < segRanges.length ? segRanges[index] : null;
          if (range != null) {
            req.headers.set(HttpHeaders.rangeHeader, range);
          }
          final resp = await req.close().timeout(const Duration(seconds: 30));
          if (resp.statusCode != 200 && resp.statusCode != 206) {
            final code = resp.statusCode;
            await resp
                .drain<void>()
                .timeout(const Duration(seconds: 10))
                .catchError((_) {});
            throw HttpException('HTTP $code');
          }
          final sink = tmp.openWrite();
          try {
            // Stall timeout: no bytes for 30 s means a dead connection;
            // abort and retry instead of hanging at low speed.
            await for (final chunk in resp.timeout(
              const Duration(seconds: 30),
            )) {
              if (item.pauseRequested) throw const _Paused();
              // Unlimited (the default) must not add a per-chunk await.
              if (limiter.limitKBs > 0) {
                await limiter.acquire(chunk.length);
                if (item.pauseRequested) throw const _Paused();
              }
              sink.add(chunk);
              written += chunk.length;
              bytesReceived += chunk.length;
              lastByteAt = DateTime.now();
              _noteBytesReceived(item, chunk.length);
              setStreamBytes(streamBytes() + chunk.length);
            }
            // No flush() before close(): close flushes, and the extra
            // await was an idle gap between segments for every worker.
          } finally {
            await sink.close();
          }
          if (written <= 0) {
            throw const HttpException('Empty HLS segment');
          }
          // Atomic publish: only complete segments exist as seg_<index>.
          // rename replaces any stale dest on Android/POSIX.
          await tmp.rename(dest.path);
          completedBytes += written;
          setDoneCount(doneCount() + 1);
          updateEstimate();
          persist(); // debounced; resume survives app kill / pause
          return;
        } catch (e) {
          // Roll back partial progress; the .tmp never counts as done.
          setStreamBytes(streamBytes() - written);
          try {
            if (await tmp.exists()) await tmp.delete();
          } catch (_) {}
          if (item.stallTimeoutRequested) {
            throw const _NoBytesTimeout();
          }
          if (parallelAborted) throw const _ParallelStalled();
          if (e is _Paused || item.pauseRequested) throw const _Paused();
          final code = e is HttpException
              ? int.tryParse(e.message.replaceAll('HTTP ', ''))
              : null;
          _diag(
            item,
            audioStream ? 'segments-audio' : 'segments-video',
            detail: diagDetailForError(e),
            retries: attempts,
            refreshes: refreshes,
          );
          if (code == 403 || code == 410) {
            if (_toggleCookieMode(item)) continue;
            // Segment/playlist URL expired: refresh once (shared across
            // workers) and retry at the same index. No low cap
            // (multi-GB safe), backoff capped at 30 s.
            refreshes++;
            if (workers > 1 && refreshes > 2) {
              // Parallel mode keeps getting refused: fall back to
              // sequential now (completed segments are kept) instead
              // of burning the full retry budget at 0 B.
              parallelAborted = true;
              throw const _ParallelStalled();
            }
            final backoffMs = min(30000, 500 << min(refreshes, 6));
            await Future.delayed(Duration(milliseconds: backoffMs));
            if (item.pauseRequested) throw const _Paused();
            if (refreshes > 5) rethrow;
            if (await refreshPlaylist()) {
              if (parallelAborted) throw const _ParallelStalled();
              if (index >= segUrls.length) {
                throw const HttpException(
                  'HLS playlist changed during download',
                );
              }
              // Fresh URLs get some budget back, never a full reset:
              // resetting to 0 made 403-refresh loop forever at 0 B.
              attempts = min(attempts, 5);
              continue;
            }
            if (attempts >= 10) rethrow;
            continue;
          }
          if (attempts >= 10) rethrow;
          // Exponential backoff: 0.5s, 1s, 2s, ... capped at 30 s.
          final backoffMs = min(30000, 500 << min(attempts, 6));
          await Future.delayed(Duration(milliseconds: backoffMs));
          if (item.pauseRequested) throw const _Paused();
        }
      }
    }

    try {
      await segDir.create(recursive: true);
    } catch (_) {}
    try {
      await runHlsWorkers(todo, workers, (index) async {
        if (item.pauseRequested) throw const _Paused();
        await fetchSegment(index);
      });
    } catch (e) {
      final parallelFailure = workers > 1 &&
          !sequentialFallback &&
          !item.pauseRequested &&
          !item.stallTimeoutRequested &&
          (e is _ParallelStalled || e is HttpException);
      if (!parallelFailure) rethrow;
      watchdog?.cancel();
      _throwIfStalled(item);
      item.error = 'Parallel download stalled; switched to sequential. / '
          'Parallel download আটকে গেছে; sequential-এ বদলে দেওয়া হয়েছে।';
      if (item.bytesReceivedThisRun == 0) item.phase = 'connecting';
      _armZeroByteWatchdog(item);
      persist();
      notifyListeners();
      await _downloadHlsStream(
        item,
        _newClient(item),
        audioStream: audioStream,
        sequentialFallback: true,
        skipConcat: skipConcat,
      );
      return;
    } finally {
      watchdog?.cancel();
    }
    if (item.pauseRequested) throw const _Paused();

    // Concatenate prefix + segment files in order into the part file via
    // a temp file + rename, so a kill mid-concat simply re-concatenates
    // on resume (segment files are only deleted after the rename).
    // Skipped when the muxer will read the segment files directly
    // (paired-audio HLS): that removes one full read+write of the
    // whole file from the merge wait.
    if (!skipConcat && (todo.isNotEmpty || existingSegs.isNotEmpty)) {
      final concatTmp = File('${file.path}.concat.tmp');
      final out = await concatTmp.open(mode: FileMode.write);
      try {
        Future<void> copyInto(File src, {bool stripId3 = false}) async {
          final raf = await src.open();
          try {
            if (stripId3) {
              // ADTS audio segments carry an ID3 tag each; leaving them
              // mid-file stops Android's AAC extractor at the first
              // internal tag (133 frames of a 212 s video, v1.4.7).
              final head = Uint8List(10);
              final read = await raf.readInto(head);
              final skip = id3v2TagLength(head.sublist(0, read));
              await raf.setPosition(skip);
            }
            final buf = Uint8List(1024 * 1024);
            while (true) {
              final n = await raf.readInto(buf);
              if (n <= 0) break;
              await out.writeFrom(buf, 0, n);
            }
          } finally {
            await raf.close();
          }
        }

        if (baseCount > 0) await copyInto(file);
        // Strip ID3 from audio segments (paired audio, or audio-only
        // main stream); TS video segments never start with ID3.
        final stripId3 =
            audioStream || (item.audioUrl == null && item.formatHeight == null);
        for (var i = baseCount; i < segUrls.length; i++) {
          await copyInto(
            File('${segDir.path}/${hlsSegmentFileName(i)}'),
            stripId3: stripId3,
          );
        }
        await out.flush();
      } finally {
        await out.close();
      }
      if (await file.exists()) await file.delete();
      await concatTmp.rename(file.path);
      if (await segDir.exists()) await segDir.delete(recursive: true);
    }
    // Stream finished: record its actual size.
    var actual = await safeFileLength(file);
    if (skipConcat && await segDir.exists()) {
      await for (final e in segDir.list()) {
        if (e is File && hlsSegmentIndex(e.path.split('/').last) != null) {
          actual += await safeFileLength(e);
        }
      }
    }
    setDoneCount(segUrls.length);
    setStreamBytes(actual);
    if (audioStream) {
      item.audioBytes = actual;
    } else {
      item.videoBytes = actual;
    }
    persist();
  }

  void _buildSegments(DownloadItem item, bool acceptRanges) {
    // Segments cover the main (video) stream only, never the paired audio.
    final size = item.videoBytes;
    if (size <= 0 || !acceptRanges || needsSequentialChunks(item.url)) {
      // googlevideo/fbcdn reject parallel ranges (HTTP 403): single segment,
      // fetched in sequential chunks by _runSegment.
      item.segments = [Segment(0, max(0, size - 1))];
      return;
    }
    final n = item.connections.clamp(1, 16);
    final chunk = (size / n).ceil();
    item.segments = [
      for (var i = 0; i < n; i++)
        if (i * chunk < size)
          Segment(i * chunk, min(size - 1, (i + 1) * chunk - 1)),
    ];
  }

  /// Sequential Range chunk size for hosts that 403 parallel/open-ended
  /// ranges (googlevideo, fbcdn).
  static const _chunkBytes = 8388608; // 8 MB

  Future<void> _runSegment(
    DownloadItem item,
    HttpClient client,
    Segment seg,
    bool acceptRanges,
  ) async {
    if (seg.done) return;
    if (needsSequentialChunks(item.url) &&
        acceptRanges &&
        item.videoBytes > 0) {
      await _runSegmentSequential(item, client, seg);
      return;
    }
    _throwIfStalled(item);
    final req = await client
        .getUrl(Uri.parse(item.url))
        .timeout(const Duration(seconds: 30));
    _applySessionHeaders(req, item.url, item: item);
    final useRange = acceptRanges && item.videoBytes > 0;
    if (useRange) {
      req.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=${seg.start + seg.downloaded}-${seg.end}',
      );
    }
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200 && resp.statusCode != 206) {
      await resp
          .drain<void>()
          .timeout(const Duration(seconds: 10))
          .catchError((_) {});
      _diag(item, 'segment', detail: 'HTTP ${resp.statusCode}');
      throw HttpException('HTTP ${resp.statusCode}');
    }
    if (useRange && resp.statusCode == 200 && seg.start + seg.downloaded > 0) {
      await resp
          .drain<void>()
          .timeout(const Duration(seconds: 10))
          .catchError((_) {});
      throw const HttpException(
        'Server does not support resume (Range ignored)',
      );
    }
    final raf = await _partFile(item).open(mode: FileMode.append);
    try {
      await raf.setPosition(seg.start + seg.downloaded);
      await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
        _throwIfStalled(item);
        await limiter.acquire(chunk.length);
        _throwIfStalled(item);
        await raf.writeFrom(chunk);
        seg.downloaded += chunk.length;
        _noteBytesReceived(item, chunk.length);
        if (item.videoBytes <= 0) {
          // Unknown size: grow segment end as data arrives.
          seg.end = seg.start + seg.downloaded - 1;
          item.videoBytes = seg.downloaded;
          item.totalBytes = item.videoBytes + item.audioBytes;
        }
        persist();
      }
    } finally {
      await raf.close();
    }
  }

  /// Download one segment in sequential 8 MB Range chunks. Used for
  /// googlevideo/fbcdn, which return HTTP 403 for parallel ranges.
  /// Resumes from seg.downloaded (may be >0 from a previous session).
  Future<void> _runSegmentSequential(
    DownloadItem item,
    HttpClient client,
    Segment seg,
  ) async {
    final raf = await _partFile(item).open(mode: FileMode.append);
    var refreshes = 0;
    try {
      while (true) {
        _throwIfStalled(item);
        final pos = seg.start + seg.downloaded;
        if (pos > seg.end) break;
        final chunkEnd = min(seg.end, pos + _chunkBytes - 1);
        // googlevideo: range goes in the query string (Range header chunks
        // 403 after ~16 MB); fbcdn: Range header as before.
        final req = await client
            .getUrl(Uri.parse(chunkUrlFor(item.url, pos, chunkEnd)))
            .timeout(const Duration(seconds: 30));
        _applySessionHeaders(req, item.url, item: item);
        if (!isGoogleVideoUrl(item.url)) {
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=$pos-$chunkEnd');
        }
        final resp = await req.close().timeout(const Duration(seconds: 30));
        if (resp.statusCode != 206 &&
            !(resp.statusCode == 200 &&
                (pos == 0 || isGoogleVideoUrl(item.url)))) {
          final code = resp.statusCode;
          await resp
              .drain<void>()
              .timeout(const Duration(seconds: 10))
              .catchError((_) {});
          // Per-URL byte budget exhausted: get a fresh URL, retry same pos.
          _diag(item, 'segment', detail: 'HTTP $code', refreshes: refreshes);
          if ((code == 403 || code == 410) && !item.pauseRequested) {
            if (_toggleCookieMode(item)) continue;
            if (refreshes < 30 && await _refreshYouTubeUrl(item)) {
              refreshes++;
              await Future.delayed(const Duration(milliseconds: 500));
              continue;
            }
          }
          throw HttpException('HTTP $code');
        }
        await raf.setPosition(pos);
        await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
          _throwIfStalled(item);
          await limiter.acquire(chunk.length);
          _throwIfStalled(item);
          await raf.writeFrom(chunk);
          seg.downloaded += chunk.length;
          _noteBytesReceived(item, chunk.length);
          persist();
        }
        // googlevideo answers query-range chunks with 200; only a non-
        // googlevideo 200 means the whole file streamed at once.
        if (resp.statusCode == 200 && !isGoogleVideoUrl(item.url)) break;
      }
    } finally {
      await raf.close();
    }
  }

  /// Download the paired audio stream to '<part>.audio' (single stream,
  /// resumable via Range when the server allows it).
  Future<void> _downloadAudio(DownloadItem item, HttpClient client) async {
    final audioPart = _audioPartFile(item);
    var existing = await safeFileLength(audioPart);
    if (item.audioBytes > 0 && existing == item.audioBytes) {
      item.audioDownloaded = existing;
      return; // already complete (e.g. paused during mux)
    }
    if (item.audioBytes > 0 && existing > item.audioBytes) {
      await audioPart.delete();
      existing = 0;
    }
    item.audioDownloaded = existing;
    if (needsSequentialChunks(item.audioUrl!) && item.audioBytes > 0) {
      // googlevideo/fbcdn 403 open-ended ranges: fetch sequential 8 MB
      // chunks, resuming from the bytes already on disk.
      final raf = await audioPart.open(mode: FileMode.append);
      var refreshes = 0;
      try {
        while (item.audioDownloaded < item.audioBytes) {
          _throwIfStalled(item);
          final pos = item.audioDownloaded;
          final chunkEnd = min(item.audioBytes - 1, pos + _chunkBytes - 1);
          final req = await client
              .getUrl(Uri.parse(chunkUrlFor(item.audioUrl!, pos, chunkEnd)))
              .timeout(const Duration(seconds: 30));
          _applySessionHeaders(req, item.audioUrl!, item: item);
          if (!isGoogleVideoUrl(item.audioUrl!)) {
            req.headers.set(HttpHeaders.rangeHeader, 'bytes=$pos-$chunkEnd');
          }
          final resp = await req.close().timeout(const Duration(seconds: 30));
          if (resp.statusCode != 206 &&
              !(resp.statusCode == 200 &&
                  (pos == 0 || isGoogleVideoUrl(item.audioUrl!)))) {
            final code = resp.statusCode;
            await resp
                .drain<void>()
                .timeout(const Duration(seconds: 10))
                .catchError((_) {});
            _diag(item, 'audio', detail: 'HTTP $code', refreshes: refreshes);
            if ((code == 403 || code == 410) && !item.pauseRequested) {
              if (_toggleCookieMode(item)) continue;
              if (refreshes < 30 &&
                  await _refreshYouTubeUrl(item, audio: true)) {
                refreshes++;
                await Future.delayed(const Duration(milliseconds: 500));
                continue;
              }
            }
            throw HttpException('Audio download failed (HTTP $code)');
          }
          await raf.setPosition(pos);
          await for (final chunk in resp.timeout(
            const Duration(seconds: 30),
          )) {
            _throwIfStalled(item);
            await limiter.acquire(chunk.length);
            _throwIfStalled(item);
            await raf.writeFrom(chunk);
            item.audioDownloaded += chunk.length;
            _noteBytesReceived(item, chunk.length);
            persist();
          }
          if (resp.statusCode == 200 && !isGoogleVideoUrl(item.audioUrl!)) {
            break;
          }
        }
      } finally {
        await raf.close();
      }
      if (item.audioDownloaded < item.audioBytes) {
        throw const HttpException('Audio download incomplete');
      }
      return;
    }
    _throwIfStalled(item);
    final req = await client
        .getUrl(Uri.parse(item.audioUrl!))
        .timeout(const Duration(seconds: 30));
    _applySessionHeaders(req, item.audioUrl!, item: item);
    if (existing > 0) {
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
    }
    final resp = await req.close().timeout(const Duration(seconds: 30));
    if (resp.statusCode != 200 && resp.statusCode != 206) {
      await resp
          .drain<void>()
          .timeout(const Duration(seconds: 10))
          .catchError((_) {});
      _diag(item, 'audio', detail: 'HTTP ${resp.statusCode}');
      throw HttpException('Audio download failed (HTTP ${resp.statusCode})');
    }
    var append = existing > 0 && resp.statusCode == 206;
    if (existing > 0 && resp.statusCode == 200) {
      // Range ignored: start the audio file over.
      append = false;
      item.audioDownloaded = 0;
    }
    if (item.audioBytes <= 0 && resp.contentLength > 0) {
      item.audioBytes = item.audioDownloaded + resp.contentLength;
      if (item.videoBytes > 0) {
        item.totalBytes = item.videoBytes + item.audioBytes;
      }
    }
    final sink = audioPart.openWrite(
      mode: append ? FileMode.append : FileMode.write,
    );
    try {
      await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
        _throwIfStalled(item);
        await limiter.acquire(chunk.length);
        _throwIfStalled(item);
        sink.add(chunk);
        item.audioDownloaded += chunk.length;
        _noteBytesReceived(item, chunk.length);
        persist();
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (item.audioBytes > 0 && item.audioDownloaded < item.audioBytes) {
      throw const HttpException('Audio download incomplete');
    }
  }

  Future<String> sha256Of(DownloadItem item) async {
    // Published file: the app-dir copy is gone, so hash through the
    // content URI natively (streamed, never loaded into memory).
    if (item.isPublished) {
      final hash = await systemChannel.invokeMethod<String>('sha256Uri', {
        'uri': item.publishedUri,
      });
      if (hash == null || hash.isEmpty) {
        throw StateError('Published file could not be read');
      }
      return hash;
    }
    final path = item.localFilePath;
    if (path == null) throw StateError('File not downloaded yet');
    final digest = await sha256.bind(File(path).openRead()).first;
    return digest.toString();
  }

  @override
  void dispose() {
    _uiTimer?.cancel();
    _persistTimer?.cancel();
    super.dispose();
  }
}

class _Paused implements Exception {
  const _Paused();
}

/// Zero bytes received within the hard timeout (see _armZeroByteWatchdog).
class _NoBytesTimeout implements Exception {
  const _NoBytesTimeout();
  @override
  String toString() => noBytesTimeoutMessage();
}

/// Pre-download free-storage check failed; message is shown as-is.
class _StorageFull implements Exception {
  final String message;
  const _StorageFull(this.message);
  @override
  String toString() => message;
}

// ---------------------------------------------------------------------------
// App / UI
// ---------------------------------------------------------------------------

final manager = DownloadManager();
const shareChannel = MethodChannel('ssdm/share');
const systemChannel = MethodChannel('ssdm/system');
final navigatorKey = GlobalKey<NavigatorState>();

/// Share-popup mode: opened via Share -> SSDM from another app.
/// Only the download popup shows over that app; the main UI never
/// appears, and choosing a quality starts the download in the
/// background and returns to the other app.
bool popupMode = false;
String? pendingShareUrl;

/// Guards against one share being delivered twice (cold-start
/// `/share` route, warm-start `onSharedText`, `getSharedText`
/// fallback) and stacking two popups for the same link. A different
/// link may still open its own popup; the same link can be shared
/// again once its popup has closed ([end]).
class SharePopupGate {
  final Set<String> _active = {};

  /// True if [url] may open a popup now (and marks it active).
  bool tryBegin(String url) => _active.add(url);

  void end(String url) => _active.remove(url);

  bool isActive(String url) => _active.contains(url);
}

final sharePopupGate = SharePopupGate();

/// Once-only guard: the first [tryFire] returns true, every later
/// call returns false. Used so a dialog's completion callback (e.g.
/// closing the share popup) and a dialog pop happen exactly once,
/// even when several paths race to trigger them (user dismissal,
/// late async completion, double-tap during the exit animation).
class OnceGuard {
  bool _fired = false;

  bool get fired => _fired;

  bool tryFire() {
    if (_fired) return false;
    _fired = true;
    return true;
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final route = WidgetsBinding.instance.platformDispatcher.defaultRouteName;
  if (route.startsWith('/share')) {
    final text = Uri.tryParse(route)?.queryParameters['text'];
    final url = text == null ? null : firstUrlInText(text);
    if (url != null) {
      popupMode = true;
      pendingShareUrl = url;
    }
  }
  await manager.init();
  runApp(const SsdmApp());
}

/// Liquid Glass theme: colorful gradient backdrop (see
/// [GlassBackground]) with frosted translucent surfaces, light borders
/// and rounded corners. Blur is limited to a few fixed areas (stats
/// card, search bar, app bar, bottom navigation) so long download
/// lists stay smooth; list cards use translucency + border only.
ThemeData glassTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF1565C0),
    brightness: brightness,
  );
  final glass = dark
      ? Colors.white.withValues(alpha: 0.08)
      : Colors.white.withValues(alpha: 0.55);
  final glassBorder = dark
      ? Colors.white.withValues(alpha: 0.18)
      : Colors.white.withValues(alpha: 0.65);
  final radius = BorderRadius.circular(20);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    brightness: brightness,
    scaffoldBackgroundColor: Colors.transparent,
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
    ),
    cardTheme: CardThemeData(
      color: glass,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: radius,
        side: BorderSide(color: glassBorder),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: scheme.surface.withValues(alpha: dark ? 0.72 : 0.80),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: glassBorder),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      indicatorColor: scheme.primary.withValues(alpha: 0.28),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: glass,
      selectedColor: scheme.primary.withValues(alpha: dark ? 0.45 : 0.30),
      side: BorderSide(color: glassBorder),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      showCheckmark: true,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: glass,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: glassBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: glassBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: scheme.primary, width: 1.5),
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.primary.withValues(alpha: 0.88),
      foregroundColor: Colors.white,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: glassBorder),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: scheme.primary.withValues(alpha: dark ? 0.78 : 0.85),
        foregroundColor: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: glassBorder),
        ),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: glass,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: glassBorder),
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        backgroundColor: glass,
        foregroundColor: scheme.onSurface,
        side: BorderSide(color: glassBorder),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: scheme.primary,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
        ),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        backgroundColor: glass,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: glassBorder),
        ),
      ),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: SegmentedButton.styleFrom(
        backgroundColor: glass,
        selectedBackgroundColor:
            scheme.primary.withValues(alpha: dark ? 0.50 : 0.35),
        side: BorderSide(color: glassBorder),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? Colors.white
            : scheme.onSurface.withValues(alpha: 0.7),
      ),
      trackColor: WidgetStateProperty.resolveWith(
        (states) => states.contains(WidgetState.selected)
            ? scheme.primary.withValues(alpha: 0.75)
            : glass,
      ),
      trackOutlineColor: WidgetStatePropertyAll(glassBorder),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: scheme.surface.withValues(alpha: dark ? 0.82 : 0.88),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: glassBorder),
      ),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surface.withValues(alpha: dark ? 0.82 : 0.88),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        side: BorderSide(color: glassBorder),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: scheme.surface.withValues(alpha: dark ? 0.88 : 0.92),
      contentTextStyle: TextStyle(color: scheme.onSurface),
      elevation: 0,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: glassBorder),
      ),
    ),
    bannerTheme: MaterialBannerThemeData(
      backgroundColor: glass,
      elevation: 0,
    ),
    listTileTheme: const ListTileThemeData(tileColor: Colors.transparent),
    dividerTheme: DividerThemeData(color: glassBorder),
  );
}

/// Colorful gradient + soft color blobs behind the glass surfaces.
class GlassBackground extends StatelessWidget {
  final Widget child;
  const GlassBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final colors = dark
        ? const [Color(0xFF0B1026), Color(0xFF14213D), Color(0xFF1B1035)]
        : const [Color(0xFFDCEEFF), Color(0xFFE6E0FF), Color(0xFFD8F5EE)];
    Widget blob(Color color, double size) => Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                color.withValues(alpha: dark ? 0.35 : 0.45),
                Colors.transparent
              ],
            ),
          ),
        );
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors,
        ),
      ),
      child: Stack(
        children: [
          Positioned(
              top: -80, left: -60, child: blob(const Color(0xFF42A5F5), 280)),
          Positioned(
              top: 180, right: -100, child: blob(const Color(0xFFAB47BC), 320)),
          Positioned(
              bottom: -90, left: 40, child: blob(const Color(0xFF26A69A), 300)),
          child,
        ],
      ),
    );
  }
}

/// Frosted glass container (blur + translucent surface + light border).
/// Use sparingly — one per fixed screen area, not per list item.
class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry? padding;
  const GlassCard({super.key, required this.child, this.margin, this.padding});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: margin,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              color: dark
                  ? Colors.white.withValues(alpha: 0.08)
                  : Colors.white.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: dark
                    ? Colors.white.withValues(alpha: 0.18)
                    : Colors.white.withValues(alpha: 0.65),
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Frosted-glass dialog: backdrop blur over the gradient, translucent
/// surface, light border. Replaces AlertDialog everywhere (Add
/// Download, quality picker, properties, menus' dialogs) so the
/// Liquid Glass look is consistent and the dialog visibly floats over
/// the app instead of reading as an opaque sheet.
class GlassDialog extends StatelessWidget {
  final Widget? icon;
  final Widget? title;
  final Widget? content;
  final List<Widget>? actions;
  const GlassDialog(
      {super.key, this.icon, this.title, this.content, this.actions});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final dialog = Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 560),
            decoration: BoxDecoration(
              // Share popup: the popup itself is solid (app-theme
              // gradient) so text stays readable; only the area
              // outside it is transparent over the sharing app.
              color: popupMode
                  ? null
                  : scheme.surface.withValues(alpha: dark ? 0.62 : 0.72),
              gradient: popupMode
                  ? const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF0D1B3E),
                        Color(0xFF1B2A6B),
                        Color(0xFF3B1D6E),
                      ],
                    )
                  : null,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: popupMode
                    ? Colors.white.withValues(alpha: 0.35)
                    : dark
                        ? Colors.white.withValues(alpha: 0.22)
                        : Colors.white.withValues(alpha: 0.70),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
            child: DefaultTextStyle.merge(
              style: popupMode ? const TextStyle(color: Colors.white) : null,
              child: IconTheme.merge(
                data: popupMode
                    ? const IconThemeData(color: Colors.white)
                    : const IconThemeData(),
                child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (icon != null) ...[
                  Center(child: icon),
                  const SizedBox(height: 12),
                ],
                if (title != null) ...[
                  DefaultTextStyle(
                    // Popup gradient is always dark: a light-mode
                    // titleLarge is near-black and unreadable on it.
                    style: popupMode
                        ? Theme.of(context)
                            .textTheme
                            .titleLarge!
                            .copyWith(color: Colors.white)
                        : Theme.of(context).textTheme.titleLarge!,
                    child: title!,
                  ),
                  const SizedBox(height: 16),
                ],
                if (content != null) Flexible(child: content!),
                if (actions != null && actions!.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: actions!,
                  ),
                ],
                ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // Popup sits on a solid dark gradient: force dark theme inside
    // so list tiles/buttons stay readable in light mode too.
    return popupMode
        ? Theme(data: glassTheme(Brightness.dark), child: dialog)
        : dialog;
  }
}

class SsdmApp extends StatefulWidget {
  const SsdmApp({super.key});
  @override
  State<SsdmApp> createState() => _SsdmAppState();
}

class _SsdmAppState extends State<SsdmApp> {
  @override
  void initState() {
    super.initState();
    shareChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedText') {
        final text = call.arguments as String?;
        final url = text == null ? null : firstUrlInText(text);
        if (url != null && mounted) {
          popupMode = true;
          manager.refreshUi();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _handleSharePopup(url);
          });
          // Ack: Kotlin keeps the text for the getSharedText
          // fallback unless Dart confirms it took the share (e.g.
          // engine warm but this handler not registered yet).
          return true;
        }
        return false;
      } else if (call.method == 'onMainActivityForeground') {
        // The main UI is in front again (e.g. opened after a share
        // popup finished). Leave popup mode only now, so HomePage
        // never flashes over the sharing app while the popup closes.
        if (popupMode) {
          popupMode = false;
          manager.refreshUi();
        }
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final pending = pendingShareUrl;
      if (pending != null) {
        pendingShareUrl = null;
        if (mounted) _handleSharePopup(pending);
        return;
      }
      // Shared text from cold start (fallback path).
      try {
        final shared = await shareChannel.invokeMethod<String>('getSharedText');
        final url = shared == null ? null : firstUrlInText(shared);
        if (url != null && mounted) {
          popupMode = true;
          manager.refreshUi();
          _handleSharePopup(url);
        }
      } catch (_) {}
    });
  }

  Future<void> _closePopup() async {
    // Keep popupMode on while ShareActivity finishes: clearing it
    // here rebuilt HomePage in the still-visible popup window (main
    // UI flash over the sharing app). Kotlin finishes ShareActivity
    // (cached engine + any download just started keep running) and
    // sends onMainActivityForeground when the main UI next comes to
    // the front, which is what clears popupMode. Only clear it here
    // if there was no ShareActivity to finish, so the main UI can
    // never get stuck transparent.
    var closed = false;
    try {
      closed =
          await shareChannel.invokeMethod<bool>('closePopup') ?? false;
    } catch (_) {}
    if (!closed && popupMode) {
      popupMode = false;
      manager.refreshUi();
    }
  }

  /// Popup over the sharing app: quality picker for video links,
  /// a simple Download dialog for other links. Either way the
  /// download starts in the background and we return to that app;
  /// the main SSDM UI is never shown.
  Future<void> _handleSharePopup(String url) async {
    // One share can arrive via the cold-start route and again via
    // onSharedText/getSharedText; only the first delivery opens a
    // popup for that link.
    if (!sharePopupGate.tryBegin(url)) return;
    try {
      await _handleSharePopupInner(url);
    } finally {
      sharePopupGate.end(url);
    }
  }

  Future<void> _handleSharePopupInner(String url) async {
    final ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    if (isVideoPageUrl(url)) {
      await showVideoQualityPicker(ctx, url, onDone: () async {
        // Release the dedupe gate when the popup closes, not when
        // this future returns: after a back-dismissal the fetch may
        // still be running, and re-sharing the same link must open
        // a fresh popup instead of being gate-blocked into a
        // transparent zombie. Duplicate deliveries of one share all
        // arrive at share time, before any dismissal, so this does
        // not reopen the double-popup path. The finally in
        // _handleSharePopup ends the gate again (idempotent).
        sharePopupGate.end(url);
        await _closePopup();
      });
      return;
    }
    if (url.toLowerCase().startsWith('magnet:') ||
        url.toLowerCase().contains('.torrent')) {
      await showTorrentDialog(ctx, url);
      await _closePopup();
      return;
    }
    // Popped guard: a double-tap during the exit animation must not
    // pop the route under the dialog as well.
    final popped = OnceGuard();
    final go = await showDialog<bool>(
      context: ctx,
      barrierColor: Colors.transparent,
      builder: (dctx) => GlassDialog(
        icon: const Icon(Icons.download, size: 36),
        title: Text(manager.t('download')),
        content: Text(url, maxLines: 3, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () {
              if (popped.tryFire()) Navigator.pop(dctx, false);
            },
            child: Text(manager.t('cancel')),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.download),
            label: Text(manager.t('download')),
            onPressed: () {
              if (popped.tryFire()) Navigator.pop(dctx, true);
            },
          ),
        ],
      ),
    );
    if (go == true) manager.add(url);
    await _closePopup();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) => MaterialApp(
        title: 'SS Download Manager',
        navigatorKey: navigatorKey,
        debugShowCheckedModeBanner: false,
        themeMode: manager.themeMode,
        theme: glassTheme(Brightness.light),
        darkTheme: glassTheme(Brightness.dark),
        builder: (context, child) => popupMode
            ? (child ?? const SizedBox.shrink())
            : GlassBackground(child: child ?? const SizedBox.shrink()),
        home: popupMode
            ? const Scaffold(backgroundColor: Colors.transparent)
            : const HomePage(),
      ),
    );
  }
}

class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});
  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage>
    with WidgetsBindingObserver {
  String _category = 'All';
  String _query = '';
  final Set<String> _offeredLinks = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    manager.onItemCompleted = (item) {
      final ctx = navigatorKey.currentContext;
      if (ctx != null) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            content: Text(
              item.isPublished
                  ? '${manager.t('completedSnack')}: ${item.fileName} '
                      '(${item.publishedPath})'
                  : '${manager.t('completedSnack')}: ${item.fileName} — '
                      '${manager.t('publishFailedNote')}',
            ),
            action: SnackBarAction(
              label: manager.t('openFile'),
              onPressed: () => manager.openItem(item),
            ),
          ),
        );
      }
    };
    // muxProgress / publishProgress handlers are registered by the
    // manager in init() so progress works on every tab.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _offerClipboard();
      // Silent update check, at most once a day; only speaks up when
      // a newer release actually exists. Never forced.
      maybeAutoCheckUpdates(context);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _offerClipboard();
    }
  }

  /// Share / clipboard entry point: video links go straight to the
  /// quality picker; other links open the Add dialog prefilled.
  void _handleIncomingLink(String url) {
    if (isVideoPageUrl(url)) {
      showVideoQualityPicker(context, url);
    } else {
      _openAdd(initialUrl: url);
    }
  }

  Future<void> _offerClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final url = data?.text == null ? null : firstUrlInText(data!.text!);
    if (url == null || !mounted) return;
    if (_offeredLinks.contains(url)) return;
    if (manager.lastClipboardOffered == url) return;
    if (manager.isDuplicate(url)) return;
    _offeredLinks.add(url);
    manager.lastClipboardOffered = url;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        icon: const Icon(Icons.link, size: 36),
        title: Text(manager.t('linkDetected')),
        content: Text(url, maxLines: 3, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(manager.t('cancel')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.download),
            label: Text(manager.t('download')),
          ),
        ],
      ),
    );
    if (go == true && mounted) _handleIncomingLink(url);
  }

  void _openAdd({String? initialUrl}) {
    showDialog(
      context: context,
      builder: (_) => AddDownloadDialog(initialUrl: initialUrl),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final cats = ['All', 'Completed', ...kCategoryExts.keys, 'Other'];
        final visible = manager.items.where((i) {
          if (_category == 'Completed') {
            if (i.status != DlStatus.completed) return false;
          } else if (_category != 'All' && i.category != _category) {
            return false;
          }
          if (_query.isNotEmpty &&
              !i.fileName.toLowerCase().contains(_query.toLowerCase()) &&
              !i.url.toLowerCase().contains(_query.toLowerCase())) {
            return false;
          }
          return true;
        }).toList();
        return Scaffold(
          appBar: AppBar(
            title: Text(manager.t('appTitle')),
            flexibleSpace: ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                child: Container(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: 0.05)
                      : Colors.white.withValues(alpha: 0.30),
                ),
              ),
            ),
            actions: [
              if (manager.activeCount > 0)
                Center(
                  child: Text(
                    formatSpeed(manager.totalSpeed),
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              IconButton(
                icon: const Icon(Icons.pause_circle_outline),
                tooltip: manager.t('pauseAll'),
                onPressed: manager.pauseAll,
              ),
              IconButton(
                icon: const Icon(Icons.play_circle_outline),
                tooltip: manager.t('resumeAll'),
                onPressed: manager.resumeAll,
              ),
            ],
          ),
          floatingActionButton: FloatingActionButton.extended(
            onPressed: () => _openAdd(),
            icon: const Icon(Icons.add),
            label: Text(manager.t('addDownload')),
          ),
          body: Column(
            children: [
              GlassCard(
                margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                padding: const EdgeInsets.all(12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _stat(
                      manager.t('totalDownloaded'),
                      formatBytes(manager.totalDownloaded),
                    ),
                    _stat(
                      manager.t('activeSpeed'),
                      formatSpeed(manager.totalSpeed),
                    ),
                    _stat(manager.t('downloading'), '${manager.activeCount}'),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                    child: TextField(
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search),
                        hintText: manager.t('search'),
                        isDense: true,
                      ),
                      onChanged: (v) => setState(() => _query = v),
                    ),
                  ),
                ),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    for (final c in cats)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: FilterChip(
                          label: Text(
                            c == 'All'
                                ? manager.t('all')
                                : c == 'Completed'
                                    ? manager.t('completed')
                                    : c,
                          ),
                          selected: _category == c,
                          onSelected: (_) => setState(() => _category = c),
                        ),
                      ),
                  ],
                ),
              ),
              if (manager.wifiBlocked)
                MaterialBanner(
                  content: Text(manager.t('wifiBlocked')),
                  leading: const Icon(Icons.wifi_off),
                  actions: [
                    TextButton(
                      onPressed: () {
                        manager.wifiOnly = false;
                        manager.saveSettings();
                        manager.resumeAll();
                      },
                      child: Text(manager.t('download')),
                    ),
                  ],
                ),
              Expanded(
                child: visible.isEmpty
                    ? Center(child: Text(manager.t('empty')))
                    : ListView.builder(
                        itemCount: visible.length,
                        itemBuilder: (context, idx) =>
                            DownloadTile(item: visible[idx]),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _stat(String label, String value) => Column(
        children: [
          Text(
            value,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      );
}

Color categoryColor(String cat) => switch (cat) {
      'Video' => Colors.red,
      'Music' => Colors.purple,
      'Images' => Colors.teal,
      'Documents' => Colors.blue,
      'Archives' => Colors.orange,
      'Apps' => Colors.green,
      _ => Colors.grey,
    };

IconData categoryIcon(String cat) => switch (cat) {
      'Video' => Icons.movie,
      'Music' => Icons.music_note,
      'Images' => Icons.image,
      'Documents' => Icons.description,
      'Archives' => Icons.folder_zip,
      'Apps' => Icons.android,
      _ => Icons.insert_drive_file,
    };

class DownloadTile extends StatelessWidget {
  final DownloadItem item;
  const DownloadTile({super.key, required this.item});

  @override
  Widget build(BuildContext context) {
    final merging =
        item.phase == 'merging' && item.status == DlStatus.downloading;
    final connecting =
        item.phase == 'connecting' && item.status == DlStatus.downloading;
    final publishing = item.publishing;
    final statusText = publishing
        ? '${manager.t('publishing')}${item.publishPercent >= 0 ? ' ${item.publishPercent}%' : ''}'
        : merging
            ? '${manager.t('merging')}${item.mergePercent >= 0 ? ' ${item.mergePercent}%' : ''}'
            : connecting
                ? manager.t('connecting')
                : manager.t(item.status.name);
    final sizeText = item.displayTotalBytes > 0
        ? '${formatBytes(item.downloadedBytes)} / ${formatBytes(item.displayTotalBytes)}'
        : formatBytes(item.downloadedBytes);
    final extra = item.status == DlStatus.downloading &&
            !merging &&
            !connecting &&
            !publishing
        ? ' • ${formatSpeed(item.speedBps)} • ETA ${formatEta(item.displayTotalBytes - item.downloadedBytes, item.speedBps)}'
        : '';
    // Glass tile: translucency + light border over the gradient
    // backdrop (no per-item blur, so long lists stay smooth).
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dark
              ? [
                  Colors.white.withValues(alpha: 0.10),
                  Colors.white.withValues(alpha: 0.04),
                ]
              : [
                  Colors.white.withValues(alpha: 0.62),
                  Colors.white.withValues(alpha: 0.38),
                ],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: dark
              ? Colors.white.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.65),
        ),
      ),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor: categoryColor(item.category).withValues(alpha: 0.15),
          child: Icon(
            categoryIcon(item.category),
            color: categoryColor(item.category),
          ),
        ),
        title: Text(
          item.fileName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: publishing && item.publishPercent >= 0
                  ? item.publishPercent / 100
                  : item.status == DlStatus.completed
                      ? 1
                      : merging && item.mergePercent >= 0
                          ? item.mergePercent / 100
                          : (item.displayTotalBytes > 0 ? item.progress : null),
            ),
            const SizedBox(height: 4),
            Text(
              '$statusText • $sizeText$extra',
              style: const TextStyle(fontSize: 12),
            ),
            if (item.error != null)
              Text(
                item.error!,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.error,
                ),
                // Detail-first error text: enough lines that the exact
                // numbers are readable in a screenshot, not ellipsized.
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
              ),
            if (item.diagnosticLine != null)
              Text(
                item.diagnosticLine!,
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
            if (item.isPublished && item.publishedPath != null)
              Text(
                item.publishedPath!,
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            if (!publishing &&
                item.status == DlStatus.completed &&
                !item.isPublished)
              Text(
                '${manager.t('publishFailedNote')}'
                '${item.publishError == null ? '' : ': ${item.publishError}'}',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.error,
                ),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!publishing &&
                (item.status == DlStatus.downloading ||
                    item.status == DlStatus.queued))
              IconButton(
                icon: const Icon(Icons.pause),
                tooltip: manager.t('pause'),
                onPressed: () => manager.pause(item),
              ),
            if (item.status == DlStatus.paused ||
                item.status == DlStatus.failed)
              IconButton(
                icon: const Icon(Icons.play_arrow),
                tooltip: manager.t('resume'),
                onPressed: () => manager.resume(item),
              ),
            if (!publishing && item.status == DlStatus.completed)
              IconButton(
                icon: const Icon(Icons.play_circle_fill),
                tooltip: manager.t('openFile'),
                onPressed: () => _open(context),
              ),
            PopupMenuButton<String>(
              onSelected: (v) => _onMenu(context, v),
              itemBuilder: (_) => [
                if (item.status == DlStatus.completed)
                  PopupMenuItem(
                    value: 'open',
                    enabled: !publishing,
                    child: Text(manager.t('openFile')),
                  ),
                if (item.status == DlStatus.completed && !item.isPublished)
                  PopupMenuItem(
                    value: 'publish',
                    enabled: !publishing,
                    child: Text(manager.t('saveToDownloads')),
                  ),
                PopupMenuItem(
                  value: 'restart',
                  enabled: !publishing,
                  child: Text(manager.t('restart')),
                ),
                PopupMenuItem(value: 'copy', child: Text(manager.t('copyUrl'))),
                PopupMenuItem(
                  value: 'props',
                  child: Text(manager.t('properties')),
                ),
                PopupMenuItem(
                  value: 'delete',
                  enabled: !publishing,
                  child: Text(manager.t('delete')),
                ),
              ],
            ),
          ],
        ),
        // Tap a completed item: retries publishing first when needed,
        // then opens with the system chooser (any player).
        onTap: item.status == DlStatus.completed && !publishing
            ? () => _open(context)
            : null,
      ),
    );
  }

  Future<void> _open(BuildContext context) async {
    final ok = await manager.openItem(item);
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(manager.t('openFailed'))),
      );
    }
  }

  Future<void> _onMenu(BuildContext context, String v) async {
    switch (v) {
      case 'open':
        await _open(context);
      case 'publish':
        await manager.publishCompleted(item);
      case 'restart':
        await manager.restart(item);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: item.url));
      case 'props':
        if (context.mounted) {
          showDialog(
            context: context,
            builder: (_) => PropertiesDialog(item: item),
          );
        }
      case 'delete':
        var deleteFile = false;
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => StatefulBuilder(
            builder: (ctx, setS) => GlassDialog(
              title: Text(manager.t('delete')),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.fileName),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(manager.t('deleteFileToo')),
                    value: deleteFile,
                    onChanged: (x) => setS(() => deleteFile = x ?? false),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(manager.t('cancel')),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(manager.t('delete')),
                ),
              ],
            ),
          ),
        );
        if (ok == true) {
          await manager.delete(item, deleteFile: deleteFile);
        }
    }
  }
}

class PropertiesDialog extends StatefulWidget {
  final DownloadItem item;
  const PropertiesDialog({super.key, required this.item});
  @override
  State<PropertiesDialog> createState() => _PropertiesDialogState();
}

class _PropertiesDialogState extends State<PropertiesDialog> {
  String? _hash;
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final i = widget.item;
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) => GlassDialog(
        title: Text(manager.t('properties')),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                i.fileName,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text('${manager.t('status')}: ${manager.t(i.status.name)}'),
              Text(
                '${manager.t('size')}: ${formatBytes(i.downloadedBytes)} / ${i.displayTotalBytes > 0 ? formatBytes(i.displayTotalBytes) : '?'}',
              ),
              SelectableText(
                '${manager.t('path')}: '
                '${i.publishedPath ?? i.savePath ?? manager.saveDir?.path ?? ''}',
              ),
              if (i.publishing)
                Text(
                  '${manager.t('publishing')}'
                  '${i.publishPercent >= 0 ? ' ${i.publishPercent}%' : ''}',
                )
              else if (i.isPublished)
                Text(manager.t('publishedNote'))
              else if (i.status == DlStatus.completed)
                SelectableText(
                  '${manager.t('publishFailedNote')}'
                  '${i.publishError == null ? '' : ': ${i.publishError}'}',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              if (i.phase != null) Text('Phase: ${i.phase}'),
              if (i.error != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  'Error: ${i.error}',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ],
              if (i.diagnosticLine != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  'Diagnostic: ${i.diagnosticLine}',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
              const SizedBox(height: 8),
              SelectableText(i.url, style: const TextStyle(fontSize: 12)),
              if (i.status == DlStatus.completed) ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: i.publishing
                          ? null
                          : () async {
                              final ok = await manager.openItem(i);
                              if (!ok && context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(manager.t('openFailed')),
                                  ),
                                );
                              }
                            },
                      icon: const Icon(Icons.play_arrow),
                      label: Text(manager.t('openFile')),
                    ),
                    if (!i.isPublished)
                      OutlinedButton.icon(
                        onPressed: i.publishing
                            ? null
                            : () => manager.publishCompleted(i),
                        icon: const Icon(Icons.save_alt),
                        label: Text(manager.t('saveToDownloads')),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 12),
              if (_hash != null)
                SelectableText(
                  '${manager.t('sha256')}:\n$_hash',
                  style: const TextStyle(fontSize: 11),
                )
              else if (i.status == DlStatus.completed)
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () async {
                          setState(() => _busy = true);
                          try {
                            final h = await manager.sha256Of(i);
                            if (mounted) setState(() => _hash = h);
                          } catch (e) {
                            if (mounted) setState(() => _hash = '$e');
                          } finally {
                            if (mounted) setState(() => _busy = false);
                          }
                        },
                  child: Text('${manager.t('compute')} ${manager.t('sha256')}'),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(manager.t('close')),
          ),
        ],
      ),
    );
  }
}

class AddDownloadDialog extends StatefulWidget {
  final String? initialUrl;
  const AddDownloadDialog({super.key, this.initialUrl});
  @override
  State<AddDownloadDialog> createState() => _AddDownloadDialogState();
}

class _AddDownloadDialogState extends State<AddDownloadDialog> {
  late final TextEditingController _url;
  final TextEditingController _name = TextEditingController();
  bool _fetching = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _url = TextEditingController(text: widget.initialUrl ?? '');
    _url.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _url.dispose();
    _name.dispose();
    super.dispose();
  }

  String get _trimmed => _url.text.trim();
  bool get _isVideo => isVideoPageUrl(_trimmed);

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null) {
      _url.text = firstUrlInText(data!.text!) ?? data.text!.trim();
    }
  }

  Future<bool> _confirmDuplicate(String url) async {
    if (!manager.isDuplicate(url)) return true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: Text(manager.t('duplicateTitle')),
        content: Text(manager.t('duplicateBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(manager.t('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(manager.t('addAnyway')),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _addDirect() async {
    final url = _trimmed;
    // Video page links (YouTube/Facebook) must go through the quality
    // picker; downloading the page itself would save an HTML file.
    if (isVideoPageUrl(url)) {
      await _fetchVideo();
      return;
    }
    if (url.toLowerCase().startsWith('magnet:') ||
        url.toLowerCase().contains('.torrent')) {
      await showTorrentDialog(context, url);
      if (mounted) Navigator.pop(context);
      return;
    }
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !(uri.scheme == 'http' || uri.scheme == 'https') ||
        uri.host.isEmpty) {
      setState(() => _error = manager.t('invalidUrl'));
      return;
    }
    if (isBatchPattern(url)) {
      for (final u in expandBatchPattern(url)) {
        manager.add(u);
      }
      if (mounted) Navigator.pop(context);
      return;
    }
    if (!await _confirmDuplicate(url)) return;
    manager.add(
      url,
      fileName: _name.text.trim().isEmpty ? null : _name.text.trim(),
    );
    if (mounted) Navigator.pop(context);
  }

  Future<void> _fetchVideo() async {
    setState(() {
      _fetching = true;
      _error = null;
    });
    try {
      final info = await fetchVideoInfo(_trimmed);
      if (!mounted) return;
      final chosen = await showDialog<VideoFormat>(
        context: context,
        builder: (ctx) => GlassDialog(
          title: Text(manager.t('chooseQuality')),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                Text(
                  info.title,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(info.source, style: const TextStyle(fontSize: 12)),
                const Divider(),
                for (final f in info.formats)
                  ListTile(
                    leading: Icon(
                      f.audioOnly ? Icons.audiotrack : Icons.videocam,
                    ),
                    title: Text(f.label),
                    subtitle: () {
                      final exact = f.sizeBytes;
                      final est = estimateFormatBytes(f, info.durationSeconds);
                      if (exact != null) return Text(formatBytes(exact));
                      if (est != null) return Text('~${formatBytes(est)}');
                      return null;
                    }(),
                    onTap: () => Navigator.pop(ctx, f),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(manager.t('cancel')),
            ),
          ],
        ),
      );
      if (chosen == null || !mounted) return;
      if (!await _confirmDuplicate(chosen.url)) return;
      final base = sanitizeFileName(info.title);
      manager.add(
        chosen.url,
        fileName: '$base.${chosen.container}',
        audioUrl: chosen.audioUrl,
        audioBytes: chosen.audioSizeBytes,
        sourceUrl: info.pageUrl.isEmpty ? null : info.pageUrl,
        formatHeight: chosen.height,
        formatFps: chosen.fps,
        isHls: chosen.isHls,
        estimatedBytes: estimateFormatBytes(chosen, info.durationSeconds) ?? 0,
        formatBitrate: chosen.bitrate ?? 0,
        extractorSource: info.extractor,
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return GlassDialog(
      title: Text(manager.t('addDownload')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _url,
              keyboardType: TextInputType.url,
              maxLines: 2,
              decoration: InputDecoration(
                labelText: manager.t('url'),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.content_paste),
                  tooltip: manager.t('paste'),
                  onPressed: _paste,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(manager.t('batchHint'), style: const TextStyle(fontSize: 12)),
            if (_isVideo) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.smart_display, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      manager.t('videoDetected'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              decoration: InputDecoration(
                labelText: manager.t('fileNameOptional'),
              ),
            ),
            if (_fetching) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 10),
                  Text(manager.t('fetching')),
                ],
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(manager.t('cancel')),
        ),
        if (_isVideo)
          FilledButton.icon(
            onPressed: _fetching ? null : _fetchVideo,
            icon: const Icon(Icons.video_library),
            label: Text(manager.t('fetchVideo')),
          ),
        FilledButton(
          onPressed: _fetching ? null : _addDirect,
          child: Text(manager.t('download')),
        ),
      ],
    );
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: Text(manager.t('settings'))),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            GlassCard(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    manager.t('connections'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Slider(
                          value: manager.connections.toDouble(),
                          min: 1,
                          max: 16,
                          divisions: 15,
                          label: '${manager.connections}',
                          onChanged: (v) {
                            manager.connections = v.round();
                            manager.saveSettings();
                          },
                        ),
                      ),
                      Text('${manager.connections}'),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    manager.t('concurrent'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: Slider(
                          value: manager.maxConcurrent.toDouble(),
                          min: 1,
                          max: 8,
                          divisions: 7,
                          label: '${manager.maxConcurrent}',
                          onChanged: (v) {
                            manager.maxConcurrent = v.round();
                            manager.saveSettings();
                            manager._pump();
                          },
                        ),
                      ),
                      Text('${manager.maxConcurrent}'),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    initialValue: '${manager.limiter.limitKBs}',
                    keyboardType: TextInputType.number,
                    decoration: InputDecoration(
                      labelText: manager.t('speedLimit'),
                    ),
                    onFieldSubmitted: (v) {
                      manager.limiter.limitKBs = int.tryParse(v) ?? 0;
                      manager.saveSettings();
                    },
                  ),
                  const SizedBox(height: 12),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(manager.t('wifiOnly')),
                    value: manager.wifiOnly,
                    onChanged: (v) {
                      manager.wifiOnly = v;
                      manager.saveSettings();
                      if (!v) manager.resumeAll();
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(manager.t('parallelSegments')),
                    subtitle: Text(manager.t('parallelSegmentsHint')),
                    value: manager.parallelSegments,
                    onChanged: (v) {
                      manager.parallelSegments = v;
                      manager.saveSettings();
                    },
                  ),
                  TextFormField(
                    initialValue: manager.folderName,
                    decoration: InputDecoration(
                      labelText: manager.t('folderName'),
                    ),
                    onFieldSubmitted: (v) async {
                      final name = sanitizeFileName(v.trim());
                      if (name.isEmpty) return;
                      manager.folderName = name;
                      final parent = manager.saveDir?.parent;
                      if (parent != null) {
                        manager.saveDir = Directory('${parent.path}/$name');
                        await manager.saveDir!.create(recursive: true);
                      }
                      manager.saveSettings();
                    },
                  ),
                  const SizedBox(height: 20),
                  Text(
                    manager.t('theme'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  SegmentedButton<ThemeMode>(
                    segments: [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text(manager.t('system')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text(manager.t('light')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.dark,
                        label: Text(manager.t('dark')),
                      ),
                    ],
                    selected: {manager.themeMode},
                    onSelectionChanged: (s) {
                      manager.themeMode = s.first;
                      manager.saveSettings();
                    },
                  ),
                  const SizedBox(height: 20),
                  Text(
                    manager.t('language'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'en', label: Text('English')),
                      ButtonSegment(value: 'bn', label: Text('বাংলা')),
                    ],
                    selected: {manager.language},
                    onSelectionChanged: (s) {
                      manager.language = s.first;
                      manager.saveSettings();
                    },
                  ),
                  const SizedBox(height: 24),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.account_circle),
                    title: Text(manager.t('ytLogin')),
                    subtitle: Text(
                      manager.youtubeLoggedIn
                          ? manager.t('ytLoggedIn')
                          : manager.t('ytNotLoggedIn'),
                    ),
                  ),
                  Row(
                    children: [
                      FilledButton(
                        onPressed: manager.openYouTubeLogin,
                        child: Text(manager.t('ytLoginButton')),
                      ),
                      const SizedBox(width: 12),
                      if (manager.youtubeLoggedIn)
                        OutlinedButton(
                          onPressed: manager.clearYouTubeLogin,
                          child: Text(manager.t('ytClearLogin')),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.folder),
                    title: Text(manager.t('saveFolder')),
                    subtitle: Text(
                      '$kPublicRelativePath\n${manager.t('publishExistingHint')}',
                    ),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.save_alt),
                    title: Text(manager.t('publishExisting')),
                    subtitle: Text(
                      manager.publishingAll
                          ? '${manager.t('publishingExisting')} '
                              '${manager.publishAllDone}/${manager.publishAllTotal}'
                          : manager.unpublishedCompleted.isEmpty
                              ? manager.t('publishAllSaved')
                              : '${manager.unpublishedCompleted.length} '
                                  '${manager.t('publishPendingCount')}',
                    ),
                    trailing: manager.publishingAll
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : FilledButton(
                            onPressed: manager.unpublishedCompleted.isEmpty
                                ? null
                                : () async {
                                    final r =
                                        await manager.publishAllCompleted();
                                    if (context.mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            '${r.published} '
                                            '${manager.t('publishDoneCount')}'
                                            '${r.failed > 0 ? ', ${r.failed} ${manager.t('publishFailedCount')}' : ''}',
                                          ),
                                        ),
                                      );
                                    }
                                  },
                            child: Text(manager.t('publishNow')),
                          ),
                  ),
                  const Divider(),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.system_update),
                    title: Text(manager.t('checkUpdates')),
                    subtitle: const Text('v$kAppVersion'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => checkForUpdates(context, manual: true),
                  ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.info_outline),
                    title: const Text('SS Download Manager v$kAppVersion'),
                    subtitle: Text(manager.t('freeNote')),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shared flows: video quality picker + torrent hand-off
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// In-app updates (GitHub releases, public repo, no login)
// ---------------------------------------------------------------------------

/// Auto check on launch, silent when up to date, offline, or the API
/// fails. A newer release shows the update popup unless snoozed:
/// "Later" snoozes 3 days, the cross (✕) 7 days (a still newer
/// release breaks the snooze). Manual check always shows.
Future<void> maybeAutoCheckUpdates(BuildContext context) async {
  try {
    if (!context.mounted) return;
    await checkForUpdates(context, manual: false);
  } catch (_) {
    // Silent by design.
  }
}

Future<void> checkForUpdates(
  BuildContext context, {
  required bool manual,
}) async {
  void snack(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  if (manual) snack(manager.t('checkingUpdates'));
  UpdateInfo info;
  try {
    info = await fetchLatestRelease();
  } catch (e) {
    // Never claim "latest version" on failure: show the exact error.
    if (manual) snack('${manager.t('updateFailed')} ($e)');
    return;
  }
  if (!isNewerVersion(info.version, kAppVersion)) {
    if (manual) snack('${manager.t('upToDate')} (v$kAppVersion)');
    return;
  }
  if (!manual) {
    final prefs = await SharedPreferences.getInstance();
    final show = shouldShowUpdatePopup(
      nowMs: DateTime.now().millisecondsSinceEpoch,
      snoozeUntilMs: prefs.getInt('updateSnoozeUntilMs') ?? 0,
      snoozedVersion: prefs.getString('updateSnoozeVersion') ?? '',
      latestVersion: info.version,
    );
    if (!show) return;
  }
  if (!context.mounted) return;
  final action = await showUpdateDialog(context, info);
  if (action == 'later' || action == 'cross') {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'updateSnoozeUntilMs',
      DateTime.now().millisecondsSinceEpoch +
          Duration(days: updateSnoozeDays(action!)).inMilliseconds,
    );
    await prefs.setString('updateSnoozeVersion', info.version);
  }
}

Future<String?> showUpdateDialog(BuildContext context, UpdateInfo info) async {
  var downloading = false;
  var progress = -1.0;
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => GlassDialog(
        icon: const Icon(Icons.system_update, size: 36),
        title: Row(
          children: [
            Expanded(
              child: Text('${manager.t('updateAvailable')}: v${info.version}'),
            ),
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: manager.t('close'),
              onPressed:
                  downloading ? null : () => Navigator.pop(ctx, 'cross'),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 320),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('v$kAppVersion → v${info.version}'),
                if (info.notes.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(info.notes),
                ],
                if (downloading) ...[
                  const SizedBox(height: 16),
                  LinearProgressIndicator(
                    value: progress >= 0 ? progress.clamp(0, 1) : null,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    progress >= 0
                        ? '${manager.t('updateDownloading')} '
                            '${(progress * 100).round()}%'
                        : manager.t('updateDownloading'),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed:
                downloading ? null : () => Navigator.pop(ctx, 'later'),
            child: Text(manager.t('updateLater')),
          ),
          FilledButton.icon(
            icon: const Icon(Icons.download),
            label: Text(manager.t('updateDownloadInstall')),
            onPressed: downloading
                ? null
                : () async {
                    setState(() {
                      downloading = true;
                      progress = -1;
                    });
                    final ok = await downloadAndInstallUpdate(
                      ctx,
                      info,
                      onProgress: (p) {
                        if (ctx.mounted) setState(() => progress = p);
                      },
                    );
                    if (!ctx.mounted) return;
                    if (ok) {
                      Navigator.pop(ctx);
                    } else {
                      setState(() => downloading = false);
                    }
                  },
          ),
        ],
      ),
    ),
  );
}

/// Download the ABI-matched APK and hand it to the Android installer.
/// Returns false (with a snackbar) on any failure; never throws.
Future<bool> downloadAndInstallUpdate(
  BuildContext context,
  UpdateInfo info, {
  void Function(double progress)? onProgress,
}) async {
  void snack(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  try {
    var abis = <String>['arm64-v8a', 'armeabi-v7a', 'x86_64'];
    try {
      final raw = await systemChannel.invokeMethod<List>('supportedAbis');
      if (raw != null && raw.isNotEmpty) {
        abis = raw.map((e) => e.toString()).toList();
      }
    } catch (_) {}
    final asset = pickApkAsset(
      info.assets,
      version: info.version,
      supportedAbis: abis,
    );
    if (asset == null) {
      snack(manager.t('updateFailed'));
      return false;
    }
    // Install-unknown-apps permission (Android 8+): send the user to
    // the system toggle first instead of failing inside the installer.
    var canInstall = true;
    try {
      canInstall =
          await systemChannel.invokeMethod<bool>('canInstallPackages') ?? true;
    } catch (_) {}
    if (!canInstall) {
      try {
        await systemChannel.invokeMethod<bool>('requestInstallPermission');
      } catch (_) {}
      snack(manager.t('updateInstallPermission'));
      return false;
    }
    final dir = await getExternalStorageDirectory() ??
        await getApplicationDocumentsDirectory();
    final dest = '${dir.path}/${asset.name}';
    await downloadUpdateApk(asset, dest, onProgress: onProgress);
    final result = await OpenFilex.open(
      dest,
      type: 'application/vnd.android.package-archive',
    );
    if (result.type != ResultType.done) {
      snack('${manager.t('updateFailed')} (${result.message})');
      return false;
    }
    return true;
  } catch (e) {
    snack('${manager.t('updateFailed')} ($e)');
    return false;
  }
}

Future<void> showTorrentDialog(BuildContext context, String url) async {
  final isMagnet = url.toLowerCase().startsWith('magnet:');
  // Popped guard: a double-tap during the exit animation must not
  // pop the route under the dialog as well.
  final popped = OnceGuard();
  final choice = await showDialog<String>(
    context: context,
    barrierColor: popupMode ? Colors.transparent : null,
    builder: (ctx) => GlassDialog(
      icon: const Icon(Icons.swap_horiz, size: 36),
      title: Text(manager.t('torrentTitle')),
      content: Text(manager.t('torrentBody')),
      actions: [
        TextButton(
          onPressed: () {
            if (popped.tryFire()) Navigator.pop(ctx);
          },
          child: Text(manager.t('cancel')),
        ),
        if (!isMagnet)
          TextButton(
            onPressed: () {
              if (popped.tryFire()) Navigator.pop(ctx, 'file');
            },
            child: Text(manager.t('downloadTorrentFile')),
          ),
        FilledButton(
          onPressed: () {
            if (popped.tryFire()) Navigator.pop(ctx, 'app');
          },
          child: Text(manager.t('openTorrentApp')),
        ),
      ],
    ),
  );
  if (choice == 'file') {
    manager.add(url);
  } else if (choice == 'app') {
    var ok = false;
    try {
      ok = await systemChannel.invokeMethod<bool>('openExternal', {
            'url': url,
          }) ??
          false;
    } catch (_) {}
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(manager.t('noTorrentApp'))));
    }
  }
}

/// Show a video-extraction failure. In share-popup mode this must be
/// a dialog the user dismisses with OK: a SnackBar followed by the
/// popup closing immediately (returning to the sharing app) was
/// effectively silent. In the main UI the SnackBar stays, since the
/// app remains in front. The returned future completes only after
/// the dialog is dismissed in popup mode, so callers close the
/// popup after the user has seen the error.
Future<void> showVideoExtractionError(
    BuildContext context, Object error) async {
  if (!popupMode) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$error')));
    return;
  }
  // Popped guard: a double-tap during the exit animation must not
  // pop the route under the dialog as well.
  final popped = OnceGuard();
  await showDialog<void>(
    context: context,
    barrierColor: Colors.transparent,
    builder: (ctx) => GlassDialog(
      icon: const Icon(Icons.error_outline, size: 36),
      title: Text(manager.t('failed')),
      content: Text('$error'),
      actions: [
        FilledButton(
          onPressed: () {
            if (popped.tryFire()) Navigator.pop(ctx);
          },
          child: Text(manager.t('ok')),
        ),
      ],
    ),
  );
}

/// Fetch formats for a YouTube/Facebook (or generic video) page URL and
/// show the quality picker; chosen format goes to the download engine.
Future<void> showVideoQualityPicker(BuildContext context, String url,
    {Future<void> Function()? onDone}) async {
  // Back during fetching dismisses this dialog (barrierDismissible
  // only blocks outside taps). Track that: popping again afterwards
  // would pop the route under it (in popup mode, the transparent
  // home route) and the picker would then open over a closing
  // activity. A user dismissal cancels the picker instead.
  var loadingClosedByUs = false;
  var loadingDismissedByUser = false;
  // onDone (closing the share popup) must run exactly once for this
  // picker, whichever path ends it: user dismissal of the loading
  // dialog, fetch error, empty formats, or a quality/Cancel choice.
  // Firing it immediately on dismissal returns the user to the
  // sharing app at once instead of leaving a transparent activity
  // blocking touches until the fetch settles; the guard stops a
  // late fetch completion from closing a newer popup.
  final doneGuard = OnceGuard();
  Future<void> fireDone() async {
    if (doneGuard.tryFire()) await onDone?.call();
  }

  final loadingDialog = showDialog<void>(
    context: context,
    barrierDismissible: false,
    barrierColor: popupMode ? Colors.transparent : null,
    builder: (_) => GlassDialog(
      content: Row(
        children: [
          const CircularProgressIndicator(),
          const SizedBox(width: 16),
          Expanded(child: Text(manager.t('fetching'))),
        ],
      ),
    ),
  );
  loadingDialog.then((_) {
    if (!loadingClosedByUs) {
      loadingDismissedByUser = true;
      // Return to the sharing app now; do not wait for the fetch.
      // Its late result is ignored below and fireDone is once-only.
      unawaited(fireDone());
    }
  });
  void closeLoading() {
    if (loadingDismissedByUser) return;
    loadingClosedByUs = true;
    Navigator.pop(context);
  }

  VideoInfo info;
  try {
    info = await fetchVideoInfo(url);
  } catch (e) {
    if (loadingDismissedByUser) {
      await fireDone();
      return;
    }
    if (context.mounted) {
      closeLoading();
      // Popup mode: waits for OK before onDone closes the popup and
      // returns to the sharing app, so the error is actually seen.
      await showVideoExtractionError(context, e);
    }
    await fireDone();
    return;
  }
  if (loadingDismissedByUser || !context.mounted) {
    await fireDone();
    return;
  }
  closeLoading();
  if (info.formats.isEmpty) {
    // A picker with only Cancel would look broken; use the same
    // extraction-error path as a failed fetch.
    if (context.mounted) {
      await showVideoExtractionError(
        context,
        VideoExtractException(
          'No downloadable formats were found for this video.',
        ),
      );
    }
    await fireDone();
    return;
  }
  // Popped guard: a double-tap during the exit animation must not
  // pop the route under the dialog as well.
  final popped = OnceGuard();
  final chosen = await showDialog<VideoFormat>(
    context: context,
    barrierColor: popupMode ? Colors.transparent : null,
    builder: (ctx) => GlassDialog(
      title: Text(manager.t('chooseQuality')),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(
          shrinkWrap: true,
          children: [
            Text(
              info.title,
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            Text(info.source, style: const TextStyle(fontSize: 12)),
            const Divider(),
            for (final f in info.formats)
              ListTile(
                leading: Icon(f.audioOnly ? Icons.audiotrack : Icons.videocam),
                title: Text(f.label),
                subtitle: () {
                  final exact = f.sizeBytes;
                  final est = estimateFormatBytes(f, info.durationSeconds);
                  if (exact != null) return Text(formatBytes(exact));
                  if (est != null) return Text('~${formatBytes(est)}');
                  return null;
                }(),
                onTap: () {
                  if (popped.tryFire()) Navigator.pop(ctx, f);
                },
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            if (popped.tryFire()) Navigator.pop(ctx);
          },
          child: Text(manager.t('cancel')),
        ),
      ],
    ),
  );
  if (chosen != null) {
    manager.add(
      chosen.url,
      fileName: '${sanitizeFileName(info.title)}.${chosen.container}',
      audioUrl: chosen.audioUrl,
      audioBytes: chosen.audioSizeBytes,
      sourceUrl: info.pageUrl.isEmpty ? null : info.pageUrl,
      formatHeight: chosen.height,
      formatFps: chosen.fps,
      isHls: chosen.isHls,
      estimatedBytes: estimateFormatBytes(chosen, info.durationSeconds) ?? 0,
      formatBitrate: chosen.bitrate ?? 0,
      extractorSource: info.extractor,
    );
  }
  await fireDone();
}

// ---------------------------------------------------------------------------
// Shell with bottom navigation (Downloads / Browser / Settings)
// ---------------------------------------------------------------------------

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tab = 0;
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: manager,
      builder: (context, _) {
        final requested = manager.requestedTab;
        if (requested != null) {
          manager.requestedTab = null;
          if (requested != _tab) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(() => _tab = requested);
            });
          }
        }
        return Scaffold(
          body: IndexedStack(
            index: _tab,
            children: [
              const DownloadsPage(),
              BrowserPage(isActive: _tab == 1),
              const SettingsPage(),
            ],
          ),
          bottomNavigationBar: ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: 0.06)
                      : Colors.white.withValues(alpha: 0.40),
                  border: Border(
                    top: BorderSide(
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white.withValues(alpha: 0.18)
                          : Colors.white.withValues(alpha: 0.65),
                    ),
                  ),
                ),
                child: NavigationBar(
                  selectedIndex: _tab,
                  onDestinationSelected: (i) => setState(() => _tab = i),
                  destinations: [
                    NavigationDestination(
                      icon: const Icon(Icons.download),
                      label: manager.t('downloads'),
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.language),
                      label: manager.t('browser'),
                    ),
                    NavigationDestination(
                      icon: const Icon(Icons.settings),
                      label: manager.t('settings'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Built-in browser with media sniffing
// ---------------------------------------------------------------------------

class _BrowserTab {
  _BrowserTab(this.controller, this.url);
  final WebViewController controller;
  String url;
  String title = '';
  double progress = 0;
  final Set<String> media = {};
  bool allowNextNav = false;
}

class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, this.isActive = false});
  final bool isActive;
  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  final List<_BrowserTab> _tabs = [];
  int _active = 0;
  final TextEditingController _address = TextEditingController();
  Timer? _sniffTimer;
  List<String> _bookmarks = [];
  final Set<String> _allowedHosts = {};
  int _blockedAds = 0;

  _BrowserTab get _tab => _tabs[_active];
  WebViewController get _controller => _tab.controller;
  String get _currentUrl => _tab.url;

  static const _adHosts = [
    'doubleclick.net', 'googlesyndication.com', 'googleadservices.com',
    'adservice.google', 'amazon-adsystem.com', 'ads.yahoo.com',
    'popads.net', 'popcash.net', 'propellerads.com', 'adsterra.com',
    'exoclick.com', 'juicyads.com', 'trafficjunky.net', 'hilltopads.com',
    'clickadu.com', 'mgid.com', 'taboola.com', 'outbrain.com',
    'revcontent.com', 'adcash.com', 'bidvertiser.com', 'yllix.com',
    'monetag.com', 'pushground.com', 'a-ads.com', 'coinzilla.com',
    'adnxs.com', 'rubiconproject.com', 'pubmatic.com', 'openx.net',
    'smartadserver.com', 'criteo.com', 'scorecardresearch.com',
  ];

  static bool _isAdHost(String host) =>
      _adHosts.any((a) => host == a || host.endsWith('.$a') || host.contains(a));

  static String _rootDomain(String host) {
    final parts = host.split('.');
    if (parts.length <= 2) return host;
    const twoLevel = {'co', 'com', 'net', 'org', 'ac', 'gov'};
    if (twoLevel.contains(parts[parts.length - 2]) && parts.length >= 3) {
      return parts.sublist(parts.length - 3).join('.');
    }
    return parts.sublist(parts.length - 2).join('.');
  }

  static const _sniffJs = r'''
(function() {
  var found = {};
  function add(u) {
    if (!u) return;
    try {
      var abs = new URL(u, location.href).href;
      if (/\.(mp4|webm|m3u8|mp3|m4a)(\?|#|$)/i.test(abs)) found[abs] = 1;
    } catch (e) {}
  }
  document.querySelectorAll('video, audio').forEach(function(v) {
    add(v.currentSrc); add(v.src);
  });
  document.querySelectorAll('source').forEach(function(s) { add(s.src); });
  try {
    performance.getEntriesByType('resource').forEach(function(r) { add(r.name); });
  } catch (e) {}
  SsdmMedia.postMessage(JSON.stringify(Object.keys(found).slice(0, 50)));
})();
''';

  // Cosmetic ad-block: hide common ad containers/iframes and kill
  // full-page click-catcher overlays used by popunder ads.
  static const _adBlockJs = r'''
(function() {
  if (window.__ssdmAdBlock) return; window.__ssdmAdBlock = 1;
  var css = document.createElement('style');
  css.textContent = [
    'ins.adsbygoogle, .adsbygoogle, [id^="google_ads"], [class*="ad-banner"],',
    '[class*="adsbox"], [id*="taboola"], [class*="taboola"], [id*="outbrain"],',
    'iframe[src*="doubleclick"], iframe[src*="googlesyndication"],',
    'iframe[src*="adsterra"], iframe[src*="popads"], iframe[src*="exoclick"],',
    'div[class*="popup-ad"], div[id*="popup-ad"], .mgbox, [class*="mgid"]',
    '{ display: none !important; }'
  ].join('');
  (document.head || document.documentElement).appendChild(css);
  setInterval(function() {
    document.querySelectorAll('div, a').forEach(function(el) {
      try {
        var s = getComputedStyle(el);
        if ((s.position === 'fixed' || s.position === 'absolute') &&
            parseInt(s.zIndex || '0') > 9000 &&
            el.offsetWidth >= innerWidth * 0.9 &&
            el.offsetHeight >= innerHeight * 0.9 &&
            !el.querySelector('video')) {
          el.style.display = 'none';
        }
      } catch (e) {}
    });
  }, 1500);
})();
''';

  @override
  void initState() {
    super.initState();
    _tabs.add(_makeTab('https://www.google.com'));
    _loadBookmarks();
    _sniffTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (widget.isActive) _sniff();
    });
  }

  Future<void> _loadBookmarks() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() => _bookmarks = prefs.getStringList('bookmarks') ?? []);
    }
  }

  Future<void> _saveBookmarks() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('bookmarks', _bookmarks);
  }

  _BrowserTab _makeTab(String url) {
    late _BrowserTab tab;
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'SsdmMedia',
        onMessageReceived: (msg) {
          try {
            final list =
                (jsonDecode(msg.message) as List).map((e) => '$e').toList();
            final before = tab.media.length;
            tab.media.addAll(list);
            if (tab.media.length != before && mounted) setState(() {});
          } catch (_) {}
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (p) {
            tab.progress = p / 100;
            if (mounted && identical(tab, _tab)) setState(() {});
          },
          onPageStarted: (url) {
            tab.media.clear();
            tab.url = url;
            if (mounted && identical(tab, _tab)) {
              setState(() => _address.text = url);
            }
          },
          onPageFinished: (url) async {
            tab.url = url;
            tab.controller.runJavaScript(_adBlockJs).catchError((_) {});
            if (identical(tab, _tab)) _sniff();
            tab.title = await tab.controller.getTitle() ?? '';
            if (mounted) setState(() {});
            final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
            if (host.contains('youtube.com') || host.contains('google.com')) {
              manager.captureYouTubeCookies();
            }
          },
          onUrlChange: (change) {
            final url = change.url ?? '';
            if (url.isEmpty) return;
            tab.url = url;
            if (mounted && identical(tab, _tab)) {
              setState(() => _address.text = url);
            }
          },
          onNavigationRequest: (req) => _onNav(tab, req),
        ),
      )
      ..loadRequest(Uri.parse(url));
    tab = _BrowserTab(controller, url)..allowNextNav = true;
    return tab;
  }

  NavigationDecision _onNav(_BrowserTab tab, NavigationRequest req) {
    final url = req.url;
    final lower = url.toLowerCase();
    if (lower.startsWith('magnet:') || lower.contains('.torrent')) {
      showTorrentDialog(context, url);
      return NavigationDecision.prevent;
    }
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return NavigationDecision.prevent;
    }
    final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    // Ad blocker: known ad/tracker hosts never load.
    if (_isAdHost(host)) {
      _blockedAds++;
      if (mounted) setState(() {});
      return NavigationDecision.prevent;
    }
    if (!req.isMainFrame) return NavigationDecision.navigate;
    if (tab.allowNextNav) {
      tab.allowNextNav = false;
      return NavigationDecision.navigate;
    }
    final currentHost = Uri.tryParse(tab.url)?.host.toLowerCase() ?? '';
    if (currentHost.isEmpty ||
        _rootDomain(host) == _rootDomain(currentHost) ||
        _allowedHosts.contains(host)) {
      return NavigationDecision.navigate;
    }
    // Cross-site jump (typical ad/popunder redirect): ask first.
    _askExternal(tab, url, host);
    return NavigationDecision.prevent;
  }

  Future<void> _askExternal(_BrowserTab tab, String url, String host) async {
    if (!mounted) return;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(manager.t('externalSite')),
        content: Text('${manager.t('externalSiteBody')}\n\n$host'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(manager.t('block')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(manager.t('allow')),
          ),
        ],
      ),
    );
    if (go == true) {
      _allowedHosts.add(host);
      tab.allowNextNav = true;
      tab.controller.loadRequest(Uri.parse(url));
    }
  }

  void _sniff() {
    _controller.runJavaScript(_sniffJs).catchError((_) {});
    _controller.runJavaScript(_adBlockJs).catchError((_) {});
  }

  @override
  void dispose() {
    _sniffTimer?.cancel();
    _address.dispose();
    super.dispose();
  }

  void _load(String url) {
    _tab.allowNextNav = true;
    _controller.loadRequest(Uri.parse(url));
  }

  void _go(String input) {
    final text = input.trim();
    if (text.isEmpty) return;
    if (text.toLowerCase().startsWith('magnet:')) {
      showTorrentDialog(context, text);
      return;
    }
    final Uri uri;
    if (text.startsWith('http://') || text.startsWith('https://')) {
      uri = Uri.parse(text);
    } else if (!text.contains(' ') && text.contains('.')) {
      uri = Uri.parse('https://$text');
    } else {
      uri = Uri.parse(
        'https://www.google.com/search?q=${Uri.encodeQueryComponent(text)}',
      );
    }
    _tab.allowNextNav = true;
    _controller.loadRequest(uri);
  }

  void _newTab([String url = 'https://www.google.com']) {
    setState(() {
      _tabs.add(_makeTab(url));
      _active = _tabs.length - 1;
      _address.text = url;
    });
  }

  void _closeTab(int i) {
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isEmpty) {
        _tabs.add(_makeTab('https://www.google.com'));
        _active = 0;
      } else if (_active >= _tabs.length) {
        _active = _tabs.length - 1;
      }
      _address.text = _tab.url;
    });
  }

  void _showTabs() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                '${manager.t('tabs')} (${_tabs.length})',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              trailing: IconButton(
                icon: const Icon(Icons.add),
                tooltip: manager.t('newTab'),
                onPressed: () {
                  Navigator.pop(ctx);
                  _newTab();
                },
              ),
            ),
            for (var i = 0; i < _tabs.length; i++)
              ListTile(
                leading: Icon(
                  i == _active ? Icons.tab : Icons.tab_outlined,
                  color: i == _active
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
                title: Text(
                  _tabs[i].title.isEmpty ? _tabs[i].url : _tabs[i].title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  _tabs[i].url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    Navigator.pop(ctx);
                    _closeTab(i);
                  },
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _active = i;
                    _address.text = _tab.url;
                  });
                },
              ),
          ],
        ),
      ),
    );
  }

  void _showBookmarks() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                manager.t('bookmarks'),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            if (_bookmarks.isEmpty)
              ListTile(title: Text(manager.t('noBookmarks'))),
            for (final url in _bookmarks)
              ListTile(
                leading: const Icon(Icons.bookmark),
                title: Text(url, maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () {
                    setState(() => _bookmarks.remove(url));
                    _saveBookmarks();
                    Navigator.pop(ctx);
                  },
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _load(url);
                },
              ),
          ],
        ),
      ),
    );
  }

  bool get _isVideoPage => isVideoPageUrl(_currentUrl);

  Future<void> _onFloatingTap() async {
    if (_isVideoPage) {
      await showVideoQualityPicker(context, _currentUrl);
      return;
    }
    final media = _tab.media.toList();
    await showModalBottomSheet(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                manager.t('detectedMedia'),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            for (final url in media)
              ListTile(
                leading: Icon(
                  url.contains('.mp3') || url.contains('.m4a')
                      ? Icons.audiotrack
                      : Icons.videocam,
                ),
                title: Text(
                  fileNameFromUrl(url),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  url,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: FilledButton(
                  onPressed: () {
                    manager.add(url);
                    Navigator.pop(ctx);
                  },
                  child: Text(manager.t('download')),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleBack() async {
    if (await _controller.canGoBack()) {
      _tab.allowNextNav = true;
      await _controller.goBack();
    } else if (_tabs.length > 1) {
      _closeTab(_active);
    } else {
      manager.requestedTab = 0;
      manager.refreshUi();
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = manager.pendingBrowserUrl;
    if (pending != null) {
      manager.pendingBrowserUrl = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _load(pending);
      });
    }
    final showFab = _isVideoPage || _tab.media.isNotEmpty;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final glassFill = dark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.white.withValues(alpha: 0.55);
    final glassBorder = dark
        ? Colors.white.withValues(alpha: 0.28)
        : Colors.white.withValues(alpha: 0.75);
    return PopScope(
      canPop: !widget.isActive,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.isActive) _handleBack();
      },
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          titleSpacing: 12,
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          flexibleSpace: ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: dark
                      ? Colors.white.withValues(alpha: 0.07)
                      : Colors.white.withValues(alpha: 0.35),
                  border: Border(bottom: BorderSide(color: glassBorder)),
                ),
              ),
            ),
          ),
          // Address bar sits at the very top (where the "Browser"
          // title used to be), three-dot menu at its corner.
          title: ClipRRect(
            borderRadius: BorderRadius.circular(16),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: TextField(
                controller: _address,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                onSubmitted: _go,
                decoration: InputDecoration(
                  hintText: 'Search or enter URL',
                  prefixIcon: const Icon(Icons.lock_outline, size: 18),
                  isDense: true,
                  filled: true,
                  fillColor: glassFill,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(color: glassBorder),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(color: glassBorder),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(
                      color: Theme.of(context).colorScheme.primary,
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
          actions: [
            IconButton(
              tooltip: manager.t('tabs'),
              onPressed: _showTabs,
              icon: Badge(
                label: Text('${_tabs.length}'),
                child: const Icon(Icons.tab_outlined),
              ),
            ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert),
              onSelected: (v) async {
                switch (v) {
                  case 'back':
                    if (await _controller.canGoBack()) {
                      _tab.allowNextNav = true;
                      _controller.goBack();
                    }
                  case 'forward':
                    if (await _controller.canGoForward()) {
                      _tab.allowNextNav = true;
                      _controller.goForward();
                    }
                  case 'reload':
                    _tab.allowNextNav = true;
                    _controller.reload();
                  case 'newTab':
                    _newTab();
                  case 'addBookmark':
                    if (_currentUrl.isNotEmpty &&
                        !_bookmarks.contains(_currentUrl)) {
                      setState(() => _bookmarks.add(_currentUrl));
                      _saveBookmarks();
                    }
                  case 'bookmarks':
                    _showBookmarks();
                  case 'copyUrl':
                    await Clipboard.setData(ClipboardData(text: _currentUrl));
                  case 'downloadPage':
                    if (_isVideoPage) {
                      showVideoQualityPicker(context, _currentUrl);
                    } else if (_currentUrl.isNotEmpty) {
                      manager.add(_currentUrl);
                    }
                }
              },
              itemBuilder: (ctx) => [
                PopupMenuItem(
                  value: 'back',
                  child: ListTile(
                    leading: const Icon(Icons.arrow_back),
                    title: Text(manager.t('back')),
                  ),
                ),
                PopupMenuItem(
                  value: 'forward',
                  child: ListTile(
                    leading: const Icon(Icons.arrow_forward),
                    title: Text(manager.t('forward')),
                  ),
                ),
                PopupMenuItem(
                  value: 'reload',
                  child: ListTile(
                    leading: const Icon(Icons.refresh),
                    title: Text(manager.t('reload')),
                  ),
                ),
                const PopupMenuDivider(),
                PopupMenuItem(
                  value: 'newTab',
                  child: ListTile(
                    leading: const Icon(Icons.add),
                    title: Text(manager.t('newTab')),
                  ),
                ),
                PopupMenuItem(
                  value: 'addBookmark',
                  child: ListTile(
                    leading: const Icon(Icons.bookmark_add_outlined),
                    title: Text(manager.t('addBookmark')),
                  ),
                ),
                PopupMenuItem(
                  value: 'bookmarks',
                  child: ListTile(
                    leading: const Icon(Icons.bookmarks_outlined),
                    title: Text(manager.t('bookmarks')),
                  ),
                ),
                PopupMenuItem(
                  value: 'copyUrl',
                  child: ListTile(
                    leading: const Icon(Icons.copy),
                    title: Text(manager.t('copyUrl')),
                  ),
                ),
                PopupMenuItem(
                  value: 'downloadPage',
                  child: ListTile(
                    leading: const Icon(Icons.download),
                    title: Text(manager.t('download')),
                  ),
                ),
                PopupMenuItem(
                  value: 'adblock',
                  enabled: false,
                  child: ListTile(
                    leading: const Icon(Icons.shield_outlined),
                    title: Text(
                      '${manager.t('adBlocker')}: $_blockedAds',
                    ),
                  ),
                ),
              ],
            ),
          ],
          bottom: (_tab.progress > 0 && _tab.progress < 1)
              ? PreferredSize(
                  preferredSize: const Size.fromHeight(3),
                  child: LinearProgressIndicator(value: _tab.progress),
                )
              : null,
        ),
        floatingActionButton: showFab
            ? FloatingActionButton.extended(
                onPressed: _onFloatingTap,
                icon: const Icon(Icons.download),
                label: Text(
                  _isVideoPage
                      ? manager.t('fetchVideo')
                      : '⬇ ${_tab.media.length}',
                ),
              )
            : null,
        body: IndexedStack(
          index: _active,
          children: [
            for (final t in _tabs) WebViewWidget(controller: t.controller),
          ],
        ),
      ),
    );
  }
}
