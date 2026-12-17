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
    test('parseGenericHtml finds mp4/m3u8', () {
      const html =
          '<video src="https://cdn.example/a.mp4"></video>'
          '<script>var u="https://cdn.example/b.m3u8?tok=1";</script>';
      final formats = parseGenericHtml(html);
      expect(formats.length, 2);
    });
  });
}
