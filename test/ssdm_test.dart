import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Same material import as lib/main.dart (deprecated on newer Flutter).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ss_download_manager/main.dart';
import 'package:ss_download_manager/update_checker.dart';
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
      expect(info.formats.first.label, contains('may stop (no HLS)'));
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
      // Adaptive (non-HLS) labels warn they may stop partway (403 budget).
      expect(
        videos.first.label,
        '1080p • MP4 • with audio • may stop (no HLS)',
      );
      expect(videos.first.hasAudio, isTrue);
      expect(videos.first.audioUrl, 'https://rr.example/audioBest');
      expect(videos.first.audioSizeBytes, 3000000);
      expect(videos.first.sizeBytes, 23000000);
      expect(videos.last.label, '360p • MP4 • with audio • may stop (no HLS)');
      // No "no audio" entries remain; audio-only keeps best per container.
      expect(info.formats.any((f) => f.label.contains('no audio')), isFalse);
      // Every adaptive video label carries the warning; audio labels don't.
      expect(
        videos.every((f) => f.label.endsWith('may stop (no HLS)')),
        isTrue,
      );
      expect(
        info.formats
            .where((f) => f.audioOnly)
            .every((f) => !f.label.contains('may stop')),
        isTrue,
      );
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
      expect(facebookUrlVariants('https://www.facebook.com/share/v/abc/'), [
        'https://www.facebook.com/share/v/abc/',
        'https://m.facebook.com/share/v/abc/',
        'https://mbasic.facebook.com/share/v/abc/',
      ]);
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
      expect(needsSequentialChunks('https://example.com/file.zip'), isFalse);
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
      expect(matchFormat(formats, height: 480, audioOnly: false)?.height, 360);
      // Audio pick is highest bitrate, ignores video formats.
      expect(
        matchFormat(formats, audioOnly: true)?.url,
        'https://gv.example/a128',
      );
      // No qualifying format -> null.
      expect(matchFormat([a(64)], height: 720, audioOnly: false), isNull);
      expect(matchFormat([v(720)], audioOnly: true), isNull);
    });
    test('parseHlsMaster keeps avc1, dedupes height, maps audio', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="Default",DEFAULT=YES,URI="https://gv.example/audio233.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",NAME="Default",DEFAULT=YES,URI="https://gv.example/audio234.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",URI="https://gv.example/subs.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,CODECS="avc1.4d401f,mp4a.40.2",RESOLUTION=640x360,FRAME-RATE=30,AUDIO="233"
https://gv.example/v360.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2500000,CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=30,AUDIO="234"
https://gv.example/v1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4500000,CODECS="vp09.00.40.08,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=30,AUDIO="234"
https://gv.example/v1080vp9.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1800000,CODECS="avc1.64001f,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=30,AUDIO="234"
https://gv.example/v1080low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1200000,CODECS="avc1.4d401f,mp4a.40.2",RESOLUTION=1280x720,AUDIO="234"
https://gv.example/v720.m3u8
''';
      final info = parseHlsMaster(
        master,
        title: 'HLS Video',
        pageUrl: 'https://youtu.be/abc123XYZ_-',
      );
      expect(info, isNotNull);
      expect(info!.title, 'HLS Video');
      expect(info.pageUrl, 'https://youtu.be/abc123XYZ_-');
      final videos = info.formats.where((f) => !f.audioOnly).toList();
      // vp09 1080p dropped; duplicate avc1 1080p keeps highest bandwidth.
      expect(videos.map((f) => f.height), [1080, 720, 360]);
      expect(videos.first.url, 'https://gv.example/v1080.m3u8');
      expect(videos.first.bitrate, 2500000);
      expect(videos.first.label, '1080p • MP4 • with audio');
      expect(videos.first.isHls, isTrue);
      expect(videos.first.hasAudio, isTrue);
      expect(videos.first.audioUrl, 'https://gv.example/audio234.m3u8');
      expect(videos.last.audioUrl, 'https://gv.example/audio233.m3u8');
      expect(videos.first.sizeBytes, isNull);
      // Audio-only appended from the best (highest group id) rendition.
      final audio = info.formats.last;
      expect(audio.audioOnly, isTrue);
      expect(audio.isHls, isTrue);
      expect(audio.label, 'Audio only • M4A');
      expect(audio.url, 'https://gv.example/audio234.m3u8');
      // No avc1 variants -> null (caller falls back to adaptive).
      expect(
        parseHlsMaster(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="vp09.00.10.08",'
          'RESOLUTION=640x360\nhttps://gv.example/v.m3u8\n',
          title: 'x',
          pageUrl: '',
        ),
        isNull,
      );
    });
    test('parseHlsMaster prefers 60fps over higher-bandwidth 30fps', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",URI="https://gv.example/a.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=8000000,CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=30,AUDIO="234"
https://gv.example/v1080p30.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=6000000,CODECS="avc1.64002a,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=60,AUDIO="234"
https://gv.example/v1080p60.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3000000,CODECS="avc1.640020,mp4a.40.2",RESOLUTION=1280x720,FRAME-RATE=60,AUDIO="234"
https://gv.example/v720p60.m3u8
''';
      final info = parseHlsMaster(master, title: 'x', pageUrl: '');
      final videos = info!.formats.where((f) => !f.audioOnly).toList();
      expect(videos.first.url, 'https://gv.example/v1080p60.m3u8');
      expect(videos.first.fps, 60);
      expect(videos.first.label, '1080p60 • MP4 • with audio');
      expect(videos[1].label, '720p60 • MP4 • with audio');
      // Refresh matching keeps 60fps at the chosen height.
      final matched = matchFormat(
        info.formats,
        height: 1080,
        fps: 60,
        audioOnly: false,
      );
      expect(matched?.fps, 60);
    });
    test('parseHlsSegments urls + duration, relative resolved', () {
      const playlist = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:5
#EXTINF:5.005,
https://gv.example/seg0.ts
#EXTINF:4.995,
seg1.ts
#EXTINF:2.500,
https://gv.example/seg2.ts
#EXT-X-ENDLIST
''';
      final parsed = parseHlsSegments(
        playlist,
        baseUrl: 'https://gv.example/plist/index.m3u8',
      );
      expect(parsed.urls, [
        'https://gv.example/seg0.ts',
        'https://gv.example/plist/seg1.ts',
        'https://gv.example/seg2.ts',
      ]);
      expect(parsed.durationSeconds, closeTo(12.5, 0.001));
      expect(parsed.ranges, [null, null, null]);
    });
    test('parseHlsSegments EXT-X-MAP init + EXT-X-BYTERANGE', () {
      const playlist = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MAP:URI="init.mp4",BYTERANGE="800@0"
#EXTINF:3.0,
#EXT-X-BYTERANGE:1000@800
media.mp4
#EXTINF:3.0,
#EXT-X-BYTERANGE:1000
media.mp4
#EXT-X-ENDLIST
''';
      final parsed = parseHlsSegments(
        playlist,
        baseUrl: 'https://gv.example/plist/index.m3u8',
      );
      // Init segment included first, in sequence; ranges exact.
      expect(parsed.urls, [
        'https://gv.example/plist/init.mp4',
        'https://gv.example/plist/media.mp4',
        'https://gv.example/plist/media.mp4',
      ]);
      expect(parsed.ranges, [
        'bytes=0-799',
        'bytes=800-1799',
        'bytes=1800-2799',
      ]);
      expect(parsed.durationSeconds, closeTo(6.0, 0.001));
    });
    test('decodeTextBody: gzipped playlist bytes decode + parse', () {
      const playlist = '#EXTM3U\n#EXTINF:5.0,\nhttps://gv.example/a0.ts\n'
          '#EXTINF:5.0,\nhttps://gv.example/a1.ts\n#EXT-X-ENDLIST\n';
      final gz = gzip.encode(utf8.encode(playlist));
      // Regression (v1.4.5, playlist-audio): compressed bytes fed to a
      // plain UTF-8 decoder threw FormatException at 0 B. Magic bytes
      // alone (no header) and an explicit gzip header both decode.
      expect(decodeTextBody(gz), playlist);
      expect(decodeTextBody(gz, contentEncoding: 'gzip'), playlist);
      final parsed = parseHlsSegments(
        decodeTextBody(gz),
        baseUrl: 'https://gv.example/audio.m3u8',
      );
      expect(parsed.urls.length, 2);
      expect(parsed.durationSeconds, closeTo(10.0, 0.001));
      // zlib/deflate body with header.
      expect(
        decodeTextBody(zlib.encode(utf8.encode(playlist)),
            contentEncoding: 'deflate'),
        playlist,
      );
      // Plain UTF-8 (incl. Bengali title + BOM) passes through.
      expect(decodeTextBody(utf8.encode('বাংলা')), 'বাংলা');
      expect(decodeTextBody(utf8.encode('\uFEFF#EXTM3U')), '#EXTM3U');
      // Malformed bytes are tolerated, never a FormatException.
      expect(() => decodeTextBody([0x8b, 0x0f, 0x80, 0x23]), returnsNormally);
      // Brotli is named, not silently garbled (identity is requested on
      // every fetch, so this should not occur in practice).
      expect(
        () => decodeTextBody([0x8b, 0x0f], contentEncoding: 'br'),
        throwsA(isA<FormatException>()
            .having((e) => e.message, 'message', contains('brotli'))),
      );
    });
    test('parseGenericHtml finds mp4/m3u8', () {
      const html = '<video src="https://cdn.example/a.mp4"></video>'
          '<script>var u="https://cdn.example/b.m3u8?tok=1";</script>';
      final formats = parseGenericHtml(html);
      expect(formats.length, 2);
    });
  });

  group('storage check + size estimate', () {
    test('neededFreeBytes muxing needs ~2.2x minus already downloaded', () {
      const gb = 1024 * 1024 * 1024;
      // 6 GB video with muxing: ~13.2 GB free required up front.
      expect(
        neededFreeBytes(totalBytes: 6 * gb, muxing: true, alreadyDownloaded: 0),
        (6 * gb * 2.2).ceil(),
      );
      // Already-downloaded part bytes reduce the additional need.
      expect(
        neededFreeBytes(
          totalBytes: 6 * gb,
          muxing: true,
          alreadyDownloaded: 2 * gb,
        ),
        (6 * gb * 2.2).ceil() - 2 * gb,
      );
      // No muxing: just the file itself.
      expect(
        neededFreeBytes(totalBytes: 500, muxing: false, alreadyDownloaded: 0),
        500,
      );
      expect(
        neededFreeBytes(totalBytes: 500, muxing: false, alreadyDownloaded: 500),
        0,
      );
      // Unknown size: check is skipped.
      expect(
        neededFreeBytes(totalBytes: -1, muxing: true, alreadyDownloaded: 0),
        0,
      );
      expect(
        neededFreeBytes(totalBytes: 0, muxing: false, alreadyDownloaded: 0),
        0,
      );
    });
    test('durationSeconds parsed and estimateFormatBytes', () {
      final info = parseYouTubePlayerResponse({
        'videoDetails': {'title': 'Long Video', 'lengthSeconds': '3600'},
        'streamingData': {
          'formats': [
            {
              'url': 'https://rr.example/v720',
              'mimeType': 'video/mp4; codecs="avc1"',
              'height': 720,
              'qualityLabel': '720p',
              'bitrate': 2000000,
            },
          ],
        },
      });
      expect(info.durationSeconds, 3600);
      // No contentLength: estimate = bitrate * duration / 8.
      expect(
        estimateFormatBytes(info.formats.first, info.durationSeconds),
        900000000,
      );
      // Exact size wins over the estimate.
      const exact = VideoFormat(
        label: '720p',
        url: 'https://rr.example/v',
        bitrate: 2000000,
        sizeBytes: 12345,
        container: 'mp4',
      );
      expect(estimateFormatBytes(exact, 3600), 12345);
      // Unknown duration/bitrate -> null.
      expect(estimateFormatBytes(exact, 0), 12345);
      const noBitrate = VideoFormat(
        label: '720p',
        url: 'https://rr.example/v',
        container: 'mp4',
      );
      expect(estimateFormatBytes(noBitrate, 3600), isNull);
      // HLS master carries duration through.
      final hls = parseHlsMaster(
        '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,'
        'CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1280x720\n'
        'https://gv.example/v720.m3u8\n',
        title: 'HLS',
        pageUrl: '',
        durationSeconds: 3600,
      );
      expect(hls!.durationSeconds, 3600);
      expect(
        estimateFormatBytes(hls.formats.first, hls.durationSeconds),
        900000000,
      );
    });
  });

  group('YouTube session (v1.4.0)', () {
    test('parseVisitorData from ytcfg', () {
      expect(
        parseVisitorData('ytcfg.set({"VISITOR_DATA":"Cgt123abc","x":1})'),
        'Cgt123abc',
      );
      expect(parseVisitorData('{"visitorData": "xyz-789"}'), 'xyz-789');
      expect(parseVisitorData('no visitor here'), isNull);
      expect(parseVisitorData('{"VISITOR_DATA":""}'), isNull);
    });

    test('isYouTubeLoggedInCookies', () {
      expect(isYouTubeLoggedInCookies(null), isFalse);
      expect(
        isYouTubeLoggedInCookies('VISITOR_INFO1_LIVE=abc; YSC=def'),
        isFalse,
      );
      expect(isYouTubeLoggedInCookies('SAPISID=abc; HSID=def'), isTrue);
      expect(
        isYouTubeLoggedInCookies('__Secure-3PAPISID=abc; SID=def'),
        isTrue,
      );
    });

    test('sapisidHashHeader', () {
      expect(sapisidHashHeader(null), isNull);
      expect(sapisidHashHeader('YSC=abc'), isNull);
      final header = sapisidHashHeader(
        'SAPISID=secretvalue',
        timestampSeconds: 1700000000,
      );
      expect(header, startsWith('SAPISIDHASH 1700000000_'));
      expect(header, isNot(contains('secretvalue')));
    });

    test('parseNewPipeResult maps streams with warning label', () {
      final info = parseNewPipeResult({
        'title': 'Movie',
        'duration': 7200,
        'videoStreams': [
          {
            'url': 'https://rr.googlevideo.com/v1080',
            'height': 1080,
            'bitrate': 4000000,
            'format': 'MPEG_4',
            'isVideoOnly': true,
          },
          {
            'url': 'https://rr.googlevideo.com/v360',
            'height': 360,
            'bitrate': 500000,
            'format': 'MPEG_4',
            'isVideoOnly': false,
          },
        ],
        'audioStreams': [
          {
            'url': 'https://rr.googlevideo.com/a1',
            'bitrate': 128000,
            'format': 'M4A',
          },
        ],
      }, pageUrl: 'https://youtu.be/abc');
      expect(info, isNotNull);
      expect(info!.formats.first.height, 1080);
      expect(info.formats.first.label, contains('may stop (no HLS)'));
      expect(info.formats.first.audioUrl, 'https://rr.googlevideo.com/a1');
      expect(info.formats.last.audioOnly, isTrue);
      expect(info.durationSeconds, 7200);
      expect(parseNewPipeResult({}, pageUrl: 'x'), isNull);
    });
  });

  group('finalize helpers', () {
    test('safeFileLength returns 0 for missing file, size for real', () async {
      expect(await safeFileLength(File('/nonexistent/ssdm/x.part')), 0);
      final f = File('${Directory.systemTemp.path}/ssdm_safe_len_test.bin');
      await f.writeAsBytes([1, 2, 3, 4, 5]);
      expect(await safeFileLength(f), 5);
      await f.delete();
      expect(await safeFileLength(f), 0);
    });
    test('chooseFinalBytes prefers actual, falls back to known', () {
      expect(chooseFinalBytes(actualBytes: 900, knownBytes: 890), 900);
      expect(chooseFinalBytes(actualBytes: 0, knownBytes: 890), 890);
    });
    test('parseMuxResult requires audio samples and track', () {
      final ok = parseMuxResult({
        'success': true,
        'videoSamples': 100,
        'audioSamples': 200,
        'hasAudioTrack': true,
        'videoDurationUs': 7200000000,
        'audioDurationUs': 7199000000,
        'firstVideoUs': 0,
        'firstAudioUs': 21000,
        'audioSampleRate': 48000,
        'audioChannels': 2,
        'error': null,
      });
      expect(ok.hasAudio, isTrue);
      expect(ok.audioDiag, 'audio 200 samples/7199s 48000Hz');
      final silent = parseMuxResult({
        'success': true,
        'videoSamples': 100,
        'audioSamples': 0,
        'hasAudioTrack': false,
        'error': 'Muxed file has no audio track',
      });
      expect(silent.hasAudio, isFalse);
      // v1.4.6 silent movie: track + samples present, but no span/offset
      // proof — must not verify.
      final unproven = parseMuxResult({
        'success': true,
        'videoSamples': 100,
        'audioSamples': 200,
        'hasAudioTrack': true,
        'error': null,
      });
      expect(unproven.hasAudio, isFalse);
      // Audio parked an hour after video start: silent whole movie.
      final lateAudio = parseMuxResult({
        'success': true,
        'videoSamples': 100,
        'audioSamples': 200,
        'hasAudioTrack': true,
        'videoDurationUs': 7200000000,
        'audioDurationUs': 7199000000,
        'firstVideoUs': 0,
        'firstAudioUs': 3600000000,
        'error': null,
      });
      expect(lateAudio.hasAudio, isFalse);
      // Audio span far shorter than video: truncated/silent tail.
      final shortAudio = parseMuxResult({
        'success': true,
        'videoSamples': 100,
        'audioSamples': 200,
        'hasAudioTrack': true,
        'videoDurationUs': 7200000000,
        'audioDurationUs': 60000000,
        'firstVideoUs': 0,
        'firstAudioUs': 0,
        'error': null,
      });
      expect(shortAudio.hasAudio, isFalse);
      expect(parseMuxResult(true).hasAudio, isFalse); // unverified legacy
      expect(parseMuxResult(null).success, isFalse);
      expect(muxFailureMessage('boom'), contains('resume'));
      expect(muxFailureMessage(null), contains('অডিও'));
      // Detail FIRST: the exact numbers must survive tile truncation
      // (v1.4.7 screenshot showed only the bilingual base text).
      final msg = muxFailureMessage(
        'Audio too short: 3s vs video 212s (133 audio samples)',
      );
      expect(msg, startsWith('Audio too short: 3s vs video 212s'));
      expect(msg, contains('resume'));
      // PlatformException wrapper from the method channel is stripped.
      expect(
        cleanMuxDetail(
          'PlatformException(error, Audio too short: 3s vs video 212s, null, null)',
        ),
        'Audio too short: 3s vs video 212s',
      );
      expect(cleanMuxDetail(null), '');
      expect(
        muxFailureMessage('boom', retrying: true),
        startsWith('boom — Audio merge failed, re-downloading'),
      );
    });
    test('id3v2TagLength strips per-segment ID3 tags', () {
      // ID3v2.4 header, syncsafe size 20, no footer.
      final tag = [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 20];
      expect(id3v2TagLength(tag), 30);
      // Footer flag adds 10.
      expect(id3v2TagLength([0x49, 0x44, 0x33, 4, 0, 0x10, 0, 0, 1, 0]), 148);
      // TS sync byte / ADTS sync / short head: no tag.
      expect(id3v2TagLength([0x47, 0x40, 0x11, 0x10, 0, 0, 0, 0, 0, 0]), 0);
      expect(id3v2TagLength([0xFF, 0xF1, 0x50, 0x80, 0, 0, 0, 0, 0, 0]), 0);
      expect(id3v2TagLength([0x49, 0x44]), 0);
      // Non-syncsafe size byte: not a valid tag.
      expect(
        id3v2TagLength([0x49, 0x44, 0x33, 4, 0, 0, 0x80, 0, 0, 0]),
        0,
      );
    });
    test('aacAudioSpecificConfig known values', () {
      // AAC LC stereo: 48 kHz -> 0x1190, 44.1 kHz -> 0x1210.
      expect(
        aacAudioSpecificConfig(sampleRate: 48000, channels: 2),
        [0x11, 0x90],
      );
      expect(
        aacAudioSpecificConfig(sampleRate: 44100, channels: 2),
        [0x12, 0x10],
      );
      expect(
        aacAudioSpecificConfig(sampleRate: 22050, channels: 1),
        [0x13, 0x88],
      );
      expect(aacAudioSpecificConfig(sampleRate: 12345, channels: 2), isNull);
      expect(aacAudioSpecificConfig(sampleRate: 48000, channels: 0), isNull);
    });
    test('adtsFrameChain exact-cover only', () {
      List<int> adtsFrame(int payload, {bool crc = false}) {
        final headerSize = crc ? 9 : 7;
        final frameLength = headerSize + payload;
        // 44.1 kHz (index 4), stereo, AAC LC; protection_absent = !crc.
        return [
          0xFF,
          crc ? 0xF0 : 0xF1,
          0x50, // profile LC (01), sf index 0100, private 0, chan hi 0
          0x80 | ((frameLength >> 11) & 0x03), // chan lo 10 + len hi
          (frameLength >> 3) & 0xFF,
          ((frameLength & 0x07) << 5) | 0x1F,
          0xFC,
          if (crc) ...[0x00, 0x00],
          ...List.filled(payload, 0xAB),
        ];
      }

      final single = adtsFrame(100);
      expect(adtsFrameChain(single), [
        (offset: 0, headerSize: 7, frameLength: 107),
      ]);
      final chain = [...adtsFrame(50), ...adtsFrame(30, crc: true)];
      expect(adtsFrameChain(chain), [
        (offset: 0, headerSize: 7, frameLength: 57),
        (offset: 57, headerSize: 9, frameLength: 39),
      ]);
      // Raw AAC payload / truncated / trailing garbage: not ADTS.
      expect(adtsFrameChain(List.filled(100, 0xAB)), isNull);
      expect(adtsFrameChain(single.sublist(0, 50)), isNull);
      expect(adtsFrameChain([...single, 0x00]), isNull);
      expect(adtsFrameChain(const []), isNull);
    });
    test('muxTimestampOrigins aligns differing rendition clocks', () {
      // Same clock within 2 s: common origin preserves sync.
      final same = muxTimestampOrigins(
        firstVideoUs: 10033333,
        firstAudioUs: 10012000,
      );
      expect(same.alignedPerTrack, isFalse);
      // Both origins carry the B-frame headroom shift.
      expect(same.videoOriginUs, 10012000 - muxPtsShiftUs);
      expect(same.audioOriginUs, 10012000 - muxPtsShiftUs);
      // Video TS at 10.03 s, raw-ADTS audio at 0: per-track alignment,
      // both start at 0 instead of video parked 10 s late.
      final adts = muxTimestampOrigins(
        firstVideoUs: 10033333,
        firstAudioUs: 0,
      );
      expect(adts.alignedPerTrack, isTrue);
      expect(adts.videoOriginUs, 10033333 - muxPtsShiftUs);
      expect(adts.audioOriginUs, -muxPtsShiftUs);
      // Audio clock an hour ahead: per-track, audio starts at 0, not
      // 3600 s into the movie (the silent-whole-movie case).
      final late = muxTimestampOrigins(
        firstVideoUs: 10033333,
        firstAudioUs: 3610033333,
      );
      expect(late.alignedPerTrack, isTrue);
      expect(late.audioOriginUs, 3610033333 - muxPtsShiftUs);
      // Unknown first PTS (-1): per-track, origin 0 until first sample.
      final unknown = muxTimestampOrigins(firstVideoUs: -1, firstAudioUs: -1);
      expect(unknown.alignedPerTrack, isTrue);
      expect(unknown.videoOriginUs, -muxPtsShiftUs);
      expect(unknown.audioOriginUs, -muxPtsShiftUs);
    });
    test('B-frame PTS deltas preserved, not bunched (stutter fix)', () {
      // Decode-order PTS (us) for 30 fps with B-frames: I,P,B,B,B,P...
      const raw = [
        66000, 200000, 100000, 133000, 166000, // I P B B B
        333000, 233000, 266000, 300000, // P B B B
      ];
      final origins = muxTimestampOrigins(
        firstVideoUs: raw.first,
        firstAudioUs: 0,
      );
      final written = [
        for (final r in raw)
          muxVideoPtsUs(rawUs: r, originUs: origins.videoOriginUs),
      ];
      // Every delta survives exactly; presentation order is even 33ms
      // steps. The old lastUs+1 clamp bunched B-frames onto the
      // P-frame timestamp (134000, 134001, 134002...) -> GOP bursts.
      for (var i = 1; i < raw.length; i++) {
        expect(written[i] - written[i - 1], raw[i] - raw[i - 1]);
      }
      final sorted = [...written]..sort();
      // Common origin (audio at 0) + shift: first frame at 66ms+250ms.
      expect(sorted.first, muxPtsShiftUs + 66000);
      for (var i = 1; i < sorted.length; i++) {
        expect(sorted[i] - sorted[i - 1], inInclusiveRange(33000, 34000));
      }
      // No negative/clamped timestamps despite PTS stepping back.
      expect(written.every((w) => w >= 0), isTrue);
    });
    test('hlsCountersNeedReset only when counters claim done over empty', () {
      expect(hlsCountersNeedReset(doneCount: 10, onDiskBytes: 0), isTrue);
      expect(hlsCountersNeedReset(doneCount: 10, onDiskBytes: 5), isFalse);
      expect(hlsCountersNeedReset(doneCount: 0, onDiskBytes: 0), isFalse);
    });
    test('hls segment names and base count reconciliation', () {
      expect(hlsSegmentFileName(7), 'seg_7');
      expect(hlsSegmentIndex('seg_7'), 7);
      expect(hlsSegmentIndex('seg_7.tmp'), isNull);
      expect(hlsSegmentIndex('other'), isNull);
      // Legacy prefix only.
      expect(
        hlsBaseSegmentCount(doneCount: 100, segFileCount: 0, partBytes: 999),
        100,
      );
      // Legacy prefix + parallel segment files.
      expect(
        hlsBaseSegmentCount(doneCount: 150, segFileCount: 50, partBytes: 999),
        100,
      );
      // Fresh parallel download: part empty, nothing trusted as prefix.
      expect(
        hlsBaseSegmentCount(doneCount: 50, segFileCount: 50, partBytes: 0),
        0,
      );
      // Counters over missing part: re-fetch everything.
      expect(
        hlsBaseSegmentCount(doneCount: 100, segFileCount: 0, partBytes: 0),
        0,
      );
    });
    test('phase persists for merging status', () {
      final item = DownloadItem(
        id: 'y',
        url: 'https://example.com/v.mp4',
        fileName: 'v.mp4',
        createdAt: 0,
        phase: 'merging',
      );
      expect(DownloadItem.fromJson(item.toJson()).phase, 'merging');
    });
    test('completed item reports finalBytes as downloaded', () {
      final item = DownloadItem(
        id: 'x',
        url: 'https://example.com/v.mp4',
        fileName: 'v.mp4',
        createdAt: 0,
        totalBytes: 100,
        segments: [Segment(0, 99, 80)],
        audioDownloaded: 10,
      );
      expect(item.downloadedBytes, 90);
      item.finalBytes = 95;
      expect(item.downloadedBytes, 95);
      final round = DownloadItem.fromJson(item.toJson());
      expect(round.finalBytes, 95);
    });
  });

  test('HLS parallel by default, total concurrency capped across streams', () {
    // v1.5.1: default connections 6, total cap 8 across video+audio
    // (toggle raises to 12), video-heavy split, and a stalled or
    // refused parallel stream falls back to sequential in the engine.
    expect(hlsWorkerCount(parallelEnabled: false, connections: 6), 6);
    expect(hlsWorkerCount(parallelEnabled: false, connections: 16), 8);
    expect(hlsWorkerCount(parallelEnabled: false, connections: 4), 4);
    expect(hlsWorkerCount(parallelEnabled: true, connections: 16), 12);
    expect(hlsWorkerCount(parallelEnabled: true, connections: 1), 1);
    expect(hlsWorkerCount(parallelEnabled: false, connections: 0), 1);
    // Video-heavy split, never above the budget.
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 8, streamCount: 2),
      [6, 2],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 6, streamCount: 2),
      [4, 2],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 4, streamCount: 2),
      [3, 1],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 16, streamCount: 2),
      [6, 2],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: true, connections: 16, streamCount: 2),
      [9, 3],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 1, streamCount: 2),
      [1, 1],
    );
    expect(
      hlsWorkerSplit(parallelEnabled: false, connections: 6, streamCount: 1),
      [6],
    );
    // Resume raises an old snapshot to the current setting, never lowers.
    expect(effectiveConnections(itemConnections: 4, currentSetting: 6), 6);
    expect(effectiveConnections(itemConnections: 8, currentSetting: 6), 8);
    expect(effectiveConnections(itemConnections: 6, currentSetting: 6), 6);
  });

  test('update version compare + ABI asset pick', () {
    expect(parseVersion('v1.5.1'), [1, 5, 1]);
    expect(parseVersion('1.5'), [1, 5, 0]);
    expect(parseVersion('1.5.1+21'), [1, 5, 1]);
    expect(parseVersion('junk'), isNull);
    expect(isNewerVersion('1.5.1', '1.5.0'), isTrue);
    expect(isNewerVersion('v1.6.0', '1.5.9'), isTrue);
    expect(isNewerVersion('1.5.0', '1.5.0'), isFalse);
    expect(isNewerVersion('1.4.9', '1.5.0'), isFalse);
    expect(isNewerVersion('2.0.0', '1.9.9'), isTrue);
    expect(kAppVersion, '1.5.12');
    // Update popup snooze: Later 3 days, cross 7 days, newer breaks it.
    expect(updateSnoozeDays('later'), 3);
    expect(updateSnoozeDays('cross'), 7);
    expect(
        shouldShowUpdatePopup(
            nowMs: 100, snoozeUntilMs: 50, snoozedVersion: '1.5.12', latestVersion: '1.5.13'),
        isTrue);
    expect(
        shouldShowUpdatePopup(
            nowMs: 100, snoozeUntilMs: 200, snoozedVersion: '1.5.13', latestVersion: '1.5.13'),
        isFalse);
    expect(
        shouldShowUpdatePopup(
            nowMs: 100, snoozeUntilMs: 200, snoozedVersion: '1.5.13', latestVersion: '1.5.14'),
        isTrue);
    const assets = [
      UpdateAsset('SSDM-v1.5.1-armeabi-v7a.apk', 'u1', 1),
      UpdateAsset('SSDM-v1.5.1-arm64-v8a.apk', 'u2', 2),
      UpdateAsset('Source code (zip)', 'u3', 3),
    ];
    expect(
      pickApkAsset(assets,
          version: '1.5.1', supportedAbis: ['arm64-v8a', 'armeabi-v7a'])?.name,
      'SSDM-v1.5.1-arm64-v8a.apk',
    );
    // Legacy naming fallback for old releases.
    const legacy = [UpdateAsset('app-arm64-v8a-release.apk', 'u', 1)];
    expect(
      pickApkAsset(legacy, version: '1.5.0', supportedAbis: ['arm64-v8a'])
          ?.name,
      'app-arm64-v8a-release.apk',
    );
    expect(
      pickApkAsset(const [], version: '1.5.1', supportedAbis: ['arm64-v8a']),
      isNull,
    );
    final info = parseLatestRelease(
      '{"tag_name":"v1.5.1","body":"notes","assets":'
      '[{"name":"SSDM-v1.5.1-arm64-v8a.apk",'
      '"browser_download_url":"https://x/y.apk","size":123}]}',
    );
    expect(info?.version, '1.5.1');
    expect(info?.assets.single.sizeBytes, 123);
    expect(parseLatestRelease('not json'), isNull);
  });

  test('parseMuxResult fastMux flag shows in audio diagnostic', () {
    final r = parseMuxResult({
      'success': true,
      'videoSamples': 5300,
      'audioSamples': 9144,
      'hasAudioTrack': true,
      'videoDurationUs': 212000000,
      'audioDurationUs': 212000000,
      'firstVideoUs': 250000,
      'firstAudioUs': 250000,
      'audioSampleRate': 44100,
      'fastMux': true,
    });
    expect(r.fastMux, isTrue);
    expect(r.hasAudio, isTrue);
    expect(r.audioDiag, contains('video 25fps'));
    expect(r.audioDiag, contains('fast'));
  });

  test('initial total falls back to estimate, never bare unknown', () {
    expect(initialTotalBytes(totalBytes: 900, estimatedBytes: 800), 900);
    expect(initialTotalBytes(totalBytes: -1, estimatedBytes: 800), 800);
    expect(initialTotalBytes(totalBytes: -1, estimatedBytes: 0), -1);
    final item = DownloadItem(
      id: 'z',
      url: 'https://example.com/v.mp4',
      fileName: 'v.mp4',
      createdAt: 0,
      totalBytes: -1,
      estimatedBytes: 1000,
      segments: [Segment(0, 1 << 60, 250)],
    );
    expect(item.displayTotalBytes, 1000);
    expect(item.progress, 0.25);
  });

  test('zero-byte timeout message is bilingual and resumable', () {
    expect(noBytesTimeoutMessage(), contains('30 seconds'));
    expect(noBytesTimeoutMessage(), contains('resume'));
    expect(noBytesTimeoutMessage(), contains('৩০ সেকেন্ডে'));
  });

  test('runHlsWorkers claims each segment exactly once', () async {
    final todo = List.generate(50, (i) => i);
    final seen = <int>[];
    await runHlsWorkers(todo, 6, (index) async {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      seen.add(index);
    }).timeout(const Duration(seconds: 5));
    expect(seen.length, 50);
    expect(seen.toSet().length, 50);
    // Empty todo and single worker also terminate.
    await runHlsWorkers(
      const [],
      6,
      (_) async {},
    ).timeout(const Duration(seconds: 5));
    final one = <int>[];
    await runHlsWorkers(const [3, 4], 1, (i) async => one.add(i));
    expect(one, [3, 4]);
  });

  group('diagnostics (v1.4.5)', () {
    test('formatDiagnostic names stream, stage, cause, counts, source', () {
      expect(
        formatDiagnostic(
          streamType: 'HLS',
          stage: 'playlist-video',
          detail: 'HTTP 403',
          retries: 2,
          refreshes: 1,
          source: 'IOS',
        ),
        'HLS • playlist-video • HTTP 403 • retry 2 • refresh 1 • src IOS',
      );
      expect(
        formatDiagnostic(streamType: 'plain', stage: 'probe'),
        'plain • probe',
      );
    });
    test('streamTypeLabel distinguishes HLS, adaptive and plain', () {
      expect(
        streamTypeLabel(isHls: true, hasAudio: true, url: 'https://x/y'),
        'HLS',
      );
      expect(
        streamTypeLabel(
          isHls: false,
          hasAudio: true,
          url: 'https://example.com/v.mp4',
        ),
        'adaptive',
      );
      expect(
        streamTypeLabel(
          isHls: false,
          hasAudio: false,
          url: 'https://rr1---sn.googlevideo.com/videoplayback?x=1',
        ),
        'adaptive',
      );
      expect(
        streamTypeLabel(
          isHls: false,
          hasAudio: false,
          url: 'https://example.com/file.zip',
        ),
        'plain',
      );
    });
    test('diagDetailForError is short and strips signed URLs', () {
      expect(
        diagDetailForError(const HttpException('HTTP 403')),
        'HTTP 403',
      );
      expect(
        diagDetailForError(
          VideoExtractException(
            'failed https://rr1.googlevideo.com/videoplayback?sig=secret',
          ),
        ),
        isNot(contains('secret')),
      );
      expect(diagDetailForError(TimeoutException('x')), 'timeout');
    });
    test('stall error surfaces real cause, login only optional', () {
      expect(stallErrorMessage(detail: null, loggedIn: false),
          contains('30 seconds'));
      final http = stallErrorMessage(detail: 'HTTP 403', loggedIn: false);
      expect(http, contains('HTTP 403'));
      expect(http, isNot(contains('No data received')));
      final wall = stallErrorMessage(
        detail: 'LOGIN_REQUIRED',
        loggedIn: false,
      );
      expect(wall, contains('bot wall without login'));
      expect(wall, contains('not required'));
      final stale = stallErrorMessage(
        detail: 'Sign in to confirm you are not a bot',
        loggedIn: true,
      );
      expect(stale, contains('optional'));
    });
    test('login wall detection and hint wording', () {
      expect(isLoginWallText('LOGIN_REQUIRED'), isTrue);
      expect(isLoginWallText('Sign in to confirm you’re not a bot'), isTrue);
      expect(isLoginWallText('HTTP 403'), isFalse);
      expect(isLoginWallText(null), isFalse);
      expect(loginWallHint(loggedIn: false), contains('not required'));
      expect(loginWallHint(loggedIn: true), contains('optional'));
    });
    test('urlIsStale: unknown age and old URLs refresh first', () {
      const now = 100000000;
      expect(urlIsStale(fetchedAtMs: 0, nowMs: now), isTrue);
      expect(urlIsStale(fetchedAtMs: now - 1000, nowMs: now), isFalse);
      expect(
        urlIsStale(fetchedAtMs: now - 2 * 3600 * 1000, nowMs: now),
        isTrue,
      );
    });
    test('diagnostic fields persist and line renders from item', () {
      final item = DownloadItem(
        id: 'd',
        url: 'https://manifest.googlevideo.com/api/manifest/hls/x',
        fileName: 'v.mp4',
        createdAt: 0,
        isHls: true,
        audioUrl: 'https://manifest.googlevideo.com/audio',
        diagStage: 'playlist-video',
        diagDetail: 'HTTP 403',
        diagRetries: 2,
        diagRefreshes: 1,
        extractorSource: 'IOS',
        urlFetchedAt: 12345,
      );
      expect(
        item.diagnosticLine,
        'HLS • playlist-video • HTTP 403 • retry 2 • refresh 1 • src IOS',
      );
      final round = DownloadItem.fromJson(item.toJson());
      expect(round.diagnosticLine, item.diagnosticLine);
      expect(round.urlFetchedAt, 12345);
      expect(round.extractorSource, 'IOS');
    });
  });

  group('publishing to Download/SSDM (v1.5.2)', () {
    test('mimeTypeForFile by extension, case/path-insensitive', () {
      expect(mimeTypeForFile('movie.mp4'), 'video/mp4');
      expect(mimeTypeForFile('MOVIE.MP4'), 'video/mp4');
      expect(mimeTypeForFile('/x/y/movie (1).mkv'), 'video/x-matroska');
      expect(mimeTypeForFile('clip.webm'), 'video/webm');
      expect(mimeTypeForFile('clip.ts'), 'video/mp2t');
      expect(mimeTypeForFile('song.m4a'), 'audio/mp4');
      expect(mimeTypeForFile('song.mp3'), 'audio/mpeg');
      expect(mimeTypeForFile('photo.JPG'), 'image/jpeg');
      expect(mimeTypeForFile('doc.pdf'), 'application/pdf');
      expect(
        mimeTypeForFile('app.apk'),
        'application/vnd.android.package-archive',
      );
      expect(mimeTypeForFile('archive.zip'), 'application/zip');
      expect(mimeTypeForFile('download.bin'), 'application/octet-stream');
      expect(mimeTypeForFile('noext'), 'application/octet-stream');
      expect(mimeTypeForFile('.hidden'), 'application/octet-stream');
      expect(mimeTypeForFile('trailing.'), 'application/octet-stream');
    });

    test('publish plan: Downloads collection, video visible to players', () {
      // Video goes to MediaStore.Downloads under Download/SSDM with a
      // video/* MIME, which is what makes MediaStore.Video queries
      // (SS Player library) list it; MediaStore.Video itself would
      // reject the Download/ relative path.
      final video = publishPlanForFile('movie.mp4');
      expect(video.collection, 'downloads');
      expect(video.relativePath, 'Download/SSDM');
      expect(video.mimeType, 'video/mp4');
      expect(video.library, 'video');
      expect(publishPlanForFile('song.m4a').library, 'audio');
      expect(publishPlanForFile('photo.png').library, 'images');
      expect(publishPlanForFile('doc.pdf').library, isNull);
      expect(publishPlanForFile('app.apk').relativePath, kPublicRelativePath);
      expect(mediaLibraryForFile('movie.mkv'), 'video');
    });

    test('publicDisplayPath joins folder + actual name only', () {
      expect(publicDisplayPath('movie.mp4'), 'Download/SSDM/movie.mp4');
      expect(
        publicDisplayPath('movie (1).mp4'),
        'Download/SSDM/movie (1).mp4',
      );
      expect(publicDisplayPath('/etc/movie.mp4'), 'Download/SSDM/movie.mp4');
    });

    test('parsePublishResult requires a URI for success', () {
      final ok = parsePublishResult({
        'success': true,
        'uri': 'content://media/external/downloads/42',
        'fileName': 'movie (1).mp4',
        'displayPath': 'Download/SSDM/movie (1).mp4',
        'sizeBytes': 1234,
      });
      expect(ok.success, isTrue);
      expect(ok.uri, 'content://media/external/downloads/42');
      expect(ok.displayPath, 'Download/SSDM/movie (1).mp4');
      expect(ok.sizeBytes, 1234);
      // Display path derived from the actual name when absent.
      final derived = parsePublishResult({
        'success': true,
        'uri': 'content://media/external/downloads/43',
        'fileName': 'a.mp4',
      });
      expect(derived.displayPath, 'Download/SSDM/a.mp4');
      // Success without a URI is failure: app-dir copy must be kept.
      final noUri = parsePublishResult({'success': true});
      expect(noUri.success, isFalse);
      expect(noUri.error, isNotNull);
      final failed = parsePublishResult({
        'success': false,
        'error': 'No space left on device',
      });
      expect(failed.success, isFalse);
      expect(failed.error, 'No space left on device');
      expect(parsePublishResult(null).success, isFalse);
      expect(parsePublishResult(true).success, isFalse);
    });

    test('needsPublish only for completed, unpublished, local file', () {
      expect(
        needsPublish(
            completed: true, publishedUri: null, localPath: '/x/a.mp4'),
        isTrue,
      );
      expect(
        needsPublish(
          completed: true,
          publishedUri: 'content://media/external/downloads/1',
          localPath: '/x/a.mp4',
        ),
        isFalse,
      );
      expect(
        needsPublish(
            completed: false, publishedUri: null, localPath: '/x/a.mp4'),
        isFalse,
      );
      expect(
        needsPublish(completed: true, publishedUri: '', localPath: '/x/a.mp4'),
        isTrue,
      );
      expect(
        needsPublish(completed: true, publishedUri: null, localPath: null),
        isFalse,
      );
    });

    test('published fields persist; old items need publishing', () {
      final old = DownloadItem(
        id: 'old',
        url: 'https://example.com/v.mp4',
        fileName: 'v.mp4',
        createdAt: 0,
        status: DlStatus.completed,
        savePath: '/data/files/SSDM/v.mp4',
      );
      // Pre-v1.5.2 completed item: migration candidate, source is the
      // legacy savePath.
      expect(old.isPublished, isFalse);
      expect(old.needsPublishing, isTrue);
      expect(old.localFilePath, '/data/files/SSDM/v.mp4');

      final item = DownloadItem(
        id: 'p',
        url: 'https://example.com/v.mp4',
        fileName: 'v.mp4',
        createdAt: 0,
        status: DlStatus.completed,
        savePath: 'Download/SSDM/v.mp4',
        publishedUri: 'content://media/external/downloads/42',
        publishedPath: 'Download/SSDM/v.mp4',
        publishError: null,
      );
      final round = DownloadItem.fromJson(item.toJson());
      expect(round.isPublished, isTrue);
      expect(round.needsPublishing, isFalse);
      expect(round.publishedUri, item.publishedUri);
      expect(round.publishedPath, 'Download/SSDM/v.mp4');
      expect(round.localPath, isNull);
      expect(round.localFilePath, isNull);

      final failed = DownloadItem(
        id: 'f',
        url: 'https://example.com/v.mp4',
        fileName: 'v.mp4',
        createdAt: 0,
        status: DlStatus.completed,
        savePath: '/data/files/SSDM/v.mp4',
        localPath: '/data/files/SSDM/v.mp4',
        publishError: 'No space left on device',
      );
      final failedRound = DownloadItem.fromJson(failed.toJson());
      expect(failedRound.needsPublishing, isTrue);
      expect(failedRound.publishError, 'No space left on device');
    });
  });

  group('share popup (v1.5.6 audit fixes)', () {
    test('SharePopupGate dedupes one share, allows re-share after close',
        () {
      final gate = SharePopupGate();
      const url = 'https://youtu.be/dQw4w9WgXcQ';
      // Cold-start route delivery wins; warm onSharedText /
      // getSharedText delivering the same link again is dropped.
      expect(gate.tryBegin(url), isTrue);
      expect(gate.tryBegin(url), isFalse);
      expect(gate.isActive(url), isTrue);
      // A different link may still open its own popup.
      expect(gate.tryBegin('https://example.com/file.zip'), isTrue);
      gate.end('https://example.com/file.zip');
      // After the popup closes, sharing the same link again works.
      gate.end(url);
      expect(gate.isActive(url), isFalse);
      expect(gate.tryBegin(url), isTrue);
    });

    testWidgets('popup extraction error is a dialog that waits for OK',
        (tester) async {
      popupMode = true;
      addTearDown(() => popupMode = false);
      var completed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showVideoExtractionError(ctx, 'boom')
                    .then((_) => completed = true),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      // Error is visible and the caller (which closes the popup and
      // returns to the sharing app) has not been released yet.
      expect(find.text('boom'), findsOneWidget);
      expect(find.text('OK'), findsOneWidget);
      expect(completed, isFalse);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('boom'), findsNothing);
      expect(completed, isTrue);
    });

    testWidgets('popup dialog title stays white in light mode',
        (tester) async {
      popupMode = true;
      addTearDown(() => popupMode = false);
      await tester.pumpWidget(
        MaterialApp(
          theme: glassTheme(Brightness.light),
          home: const Scaffold(
            body: GlassDialog(
              title: Text('Choose quality'),
              content: Text('body'),
            ),
          ),
        ),
      );
      final titleContext = tester.element(find.text('Choose quality'));
      expect(
        DefaultTextStyle.of(titleContext).style.color,
        Colors.white,
      );
    });

    test('OnceGuard fires exactly once (onDone / dialog pop guard)', () {
      final guard = OnceGuard();
      expect(guard.fired, isFalse);
      // First path to end the picker/dialog wins...
      expect(guard.tryFire(), isTrue);
      expect(guard.fired, isTrue);
      // ...late fetch completion, error path and double-taps do not
      // fire again (which would close a newer popup / pop home).
      expect(guard.tryFire(), isFalse);
      expect(guard.tryFire(), isFalse);
      // Each dialog/picker gets its own guard.
      expect(OnceGuard().tryFire(), isTrue);
    });

    testWidgets('double-tap on extraction error OK keeps home route',
        (tester) async {
      popupMode = true;
      addTearDown(() => popupMode = false);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showVideoExtractionError(ctx, 'boom'),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('OK'), findsOneWidget);
      // Second tap lands during the exit animation; without the
      // popped guard it would pop the home route too.
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('OK'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('boom'), findsNothing);
      expect(find.text('go'), findsOneWidget);
    });

    testWidgets('double-tap on torrent Cancel keeps home route',
        (tester) async {
      popupMode = true;
      addTearDown(() => popupMode = false);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () =>
                    showTorrentDialog(ctx, 'magnet:?xt=urn:btih:abc'),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(milliseconds: 16));
      await tester.tap(find.text('Cancel'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.text('Cancel'), findsNothing);
      expect(find.text('go'), findsOneWidget);
    });

    testWidgets('main-UI extraction error stays a SnackBar', (tester) async {
      popupMode = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () => showVideoExtractionError(ctx, 'boom'),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pump();
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.text('boom'), findsOneWidget);
      expect(find.text('OK'), findsNothing);
    });
  });
}
