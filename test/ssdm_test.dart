import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ss_download_manager/main.dart';
import 'package:ss_download_manager/video_extractor.dart';

void main() {
  group('batch + category', () {
    test('expandBatchPattern pads numbers', () {
      expect(expandBatchPattern('https://x.com/file[01-03].zip'), [
        'https://x.com/file01.zip',
        'https://x.com/file02.zip',
        'https://x.com/file03.zip',
      ]);
      expect(expandBatchPattern('https://x.com/a.zip'), [
        'https://x.com/a.zip',
      ]);
    });
    test('sanitizeFileName truncates long Bengali title by bytes', () {
      // Bengali chars are 3 UTF-8 bytes each; char-count truncation used to
      // exceed the 255-byte filesystem limit and fail file creation.
      final longTitle = 'বাংলা ভিডিওর লম্বা শিরোনাম ' * 20;
      final name = sanitizeFileName('$longTitle.mp4');
      expect(utf8.encode(name).length, lessThanOrEqualTo(120));
      expect(name, endsWith('.mp4'));
      // Title-only form (call sites append the extension afterwards).
      final stem = sanitizeFileName(longTitle);
      expect(utf8.encode('$stem.mp4').length, lessThanOrEqualTo(120));
      expect(sanitizeFileName('a/b:c*.mp4'), 'a_b_c_.mp4');
      expect(sanitizeFileName('   '), 'download');
    });
    test('categoryForFile', () {
      expect(categoryForFile('movie.mp4'), 'Video');
      expect(categoryForFile('song.MP3'), 'Music');
      expect(categoryForFile('app.apk'), 'Apps');
      expect(categoryForFile('data.xyz'), 'Other');
    });
  });

  group('YouTube', () {
    test('extractYouTubeId all forms', () {
      expect(
        extractYouTubeId('https://www.youtube.com/watch?v=dQw4w9WgXcQ'),
        'dQw4w9WgXcQ',
      );
      expect(
        extractYouTubeId('https://youtu.be/dQw4w9WgXcQ?t=5'),
        'dQw4w9WgXcQ',
      );
      expect(
        extractYouTubeId('https://www.youtube.com/shorts/abc123XYZ_-'),
        'abc123XYZ_-',
      );
      expect(extractYouTubeId('https://example.com/watch?v=abc'), isNull);
    });
    test('parseYouTubePlayerResponse keeps direct urls only', () {
      final info = parseYouTubePlayerResponse({
        'videoDetails': {'title': 'Test Video'},
        'streamingData': {
          'formats': [
            {
              'url': 'https://rr.example/v720',
              'mimeType': 'video/mp4; codecs="avc1"',
              'height': 720,
              'qualityLabel': '720p',
              'contentLength': '10485760',
            },
            {
              'signatureCipher': 's=abc&url=https://rr.example/ciphered',
              'mimeType': 'video/mp4',
              'height': 1080,
            },
          ],
          'adaptiveFormats': [
            {
              'url': 'https://rr.example/audio',
              'mimeType': 'audio/mp4; codecs="mp4a"',
              'bitrate': 128000,
            },
          ],
        },
      });
      expect(info.title, 'Test Video');
      expect(info.formats.length, 2);
      expect(info.formats.first.label, contains('720p'));
      expect(info.formats.first.hasAudio, isTrue);
      expect(info.formats.last.audioOnly, isTrue);
    });
    test('adaptive video-only MP4 is paired with best audio', () {
      // Current YouTube ANDROID responses: no progressive formats, only
      // adaptive video-only + audio-only streams.
      final info = parseYouTubePlayerResponse({
        'videoDetails': {'title': 'Adaptive Only'},
        'streamingData': {
          'adaptiveFormats': [
            {
              'url': 'https://rr.example/v1080mp4',
              'mimeType': 'video/mp4; codecs="avc1.640028"',
              'height': 1080,
              'fps': 30,
              'bitrate': 2500000,
              'qualityLabel': '1080p',
              'contentLength': '20000000',
            },
            {
              'url': 'https://rr.example/v1080webm',
              'mimeType': 'video/webm; codecs="vp9"',
              'height': 1080,
              'fps': 30,
              'bitrate': 2200000,
              'qualityLabel': '1080p',
              'contentLength': '18000000',
            },
            {
              'url': 'https://rr.example/v360mp4',
              'mimeType': 'video/mp4; codecs="avc1.42001E"',
              'height': 360,
              'fps': 30,
              'bitrate': 500000,
              'qualityLabel': '360p',
              'contentLength': '5000000',
            },
            {
              'url': 'https://rr.example/audioLow',
              'mimeType': 'audio/mp4; codecs="mp4a.40.5"',
              'bitrate': 48000,
              'contentLength': '1000000',
            },
            {
              'url': 'https://rr.example/audioBest',
              'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
              'bitrate': 128000,
              'contentLength': '3000000',
            },
            {
              'url': 'https://rr.example/audioWebm',
              'mimeType': 'audio/webm; codecs="opus"',
              'bitrate': 160000,
              'contentLength': '3500000',
            },
          ],
        },
      });
      final videos = info.formats.where((f) => !f.audioOnly).toList();
      // WEBM 1080p hidden because MP4 1080p exists.
      expect(videos.length, 2);
      expect(videos.first.label, '1080p • MP4 • with audio');
      expect(videos.first.hasAudio, isTrue);
      expect(videos.first.audioUrl, 'https://rr.example/audioBest');
      expect(videos.first.audioSizeBytes, 3000000);
      expect(videos.first.sizeBytes, 23000000);
      expect(videos.last.label, '360p • MP4 • with audio');
      // No "no audio" entries remain; audio-only keeps best per container.
      expect(info.formats.any((f) => f.label.contains('no audio')), isFalse);
      final audios = info.formats.where((f) => f.audioOnly).toList();
      expect(audios.length, 2);
      expect(
        audios.map((f) => f.url),
        containsAll([
          'https://rr.example/audioBest',
          'https://rr.example/audioWebm',
        ]),
      );
    });
  });

  group('Facebook', () {
    test('parseFacebookHtml HD/SD with escapes', () {
      const html =
          r'{"playable_url_quality_hd":"https:\/\/video.example\/hd.mp4?x=1\u0026y=2","playable_url":"https:\/\/video.example\/sd.mp4"}';
      final formats = parseFacebookHtml(html);
      expect(formats.length, 2);
      expect(formats.first.label, contains('HD'));
      expect(formats.first.url, 'https://video.example/hd.mp4?x=1&y=2');
      expect(formats.last.label, contains('SD'));
    });
    test('isFacebookUrl', () {
      expect(
        isFacebookUrl('https://www.facebook.com/page/videos/123/'),
        isTrue,
      );
      expect(isFacebookUrl('https://fb.watch/abc123/'), isTrue);
      expect(isFacebookUrl('https://example.com/videos/1'), isFalse);
    });
    test('facebookUrlVariants tries m and mbasic hosts', () {
      expect(
        facebookUrlVariants('https://www.facebook.com/share/v/abc/'),
        [
          'https://www.facebook.com/share/v/abc/',
          'https://m.facebook.com/share/v/abc/',
          'https://mbasic.facebook.com/share/v/abc/',
        ],
      );
      expect(facebookUrlVariants('https://fb.watch/abc/'), [
        'https://fb.watch/abc/',
      ]);
    });
    test('needsSequentialChunks detects googlevideo/fbcdn only', () {
      expect(
        needsSequentialChunks(
          'https://rr3---sn-abc.googlevideo.com/videoplayback?id=x',
        ),
        isTrue,
      );
      expect(
        needsSequentialChunks(
          'https://video.xx.fbcdn.net/v/t42.1790-2/abc.mp4',
        ),
        isTrue,
      );
      expect(
        needsSequentialChunks('https://example.com/file.zip'),
        isFalse,
      );
      expect(needsSequentialChunks('not a url'), isFalse);
    });
    test('chunkUrlFor uses query range for googlevideo only', () {
      expect(
        chunkUrlFor(
          'https://rr3---sn-abc.googlevideo.com/videoplayback?id=x&itag=137',
          8388608,
          16777215,
        ),
        'https://rr3---sn-abc.googlevideo.com/videoplayback?id=x&itag=137'
        '&range=8388608-16777215',
      );
      expect(
        chunkUrlFor('https://rr1.googlevideo.com/videoplayback', 0, 99),
        'https://rr1.googlevideo.com/videoplayback?range=0-99',
      );
      const fb = 'https://video.xx.fbcdn.net/v/abc.mp4?oh=1';
      expect(chunkUrlFor(fb, 0, 99), fb);
      const other = 'https://example.com/file.zip';
      expect(chunkUrlFor(other, 0, 99), other);
    });
    test('matchFormat picks same height, closest fallback, best audio', () {
      VideoFormat v(int h) => VideoFormat(
        label: '${h}p',
        url: 'https://gv.example/$h',
        height: h,
        container: 'mp4',
      );
      VideoFormat a(int kbps) => VideoFormat(
        label: 'Audio $kbps',
        url: 'https://gv.example/a$kbps',
        bitrate: kbps * 1000,
        container: 'm4a',
        audioOnly: true,
      );
      final formats = [v(1080), v(720), v(360), a(64), a(128)];
      // Same height wins.
      expect(
        matchFormat(formats, height: 720, audioOnly: false)?.url,
        'https://gv.example/720',
      );
      // Missing height falls back to closest (480 -> 360 is 120 away,
      // 720 is 240 away).
      expect(
        matchFormat(formats, height: 480, audioOnly: false)?.height,
        360,
      );
      // Audio pick is highest bitrate, ignores video formats.
      expect(
        matchFormat(formats, audioOnly: true)?.url,
        'https://gv.example/a128',
      );
      // No qualifying format -> null.
      expect(matchFormat([a(64)], height: 720, audioOnly: false), isNull);
      expect(matchFormat([v(720)], audioOnly: true), isNull);
    });
    test('parseGenericHtml finds mp4/m3u8', () {
      const html =
          '<video src="https://cdn.example/a.mp4"></video>'
          '<script>var u="https://cdn.example/b.m3u8?tok=1";</script>';
      final formats = parseGenericHtml(html);
      expect(formats.length, 2);
    });
  });
}
