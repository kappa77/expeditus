import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' show BaseClient;

import 'package:expeditus/src/services/youtube_http_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

const _videoId = 'GGBvvCvoW0U';
const _videoUrl = 'https://rr1---sn-8jxl.googlevideo.com/videoplayback?itag=137';
const _audioUrl = 'https://rr1---sn-8jxl.googlevideo.com/videoplayback?itag=140';
const _videoBytes = 18105813;
const _audioBytes = 1189450;

/// A fake of the two hosts the extractor talks to. It mirrors what googlevideo
/// does for some videos: `HEAD` and a `GET` without `Range` get a 403, while a
/// ranged `GET` is served with 206.
class _FakeYouTube extends BaseClient {
  _FakeYouTube({this.audioWithoutContentLength = false});

  final bool audioWithoutContentLength;
  final bool alwaysForbidden = false;
  final requests = <({String method, Uri url, String? range})>[];
  http.Request? lastRequest;

  Map<String, Object?> _format(
    int itag,
    String url,
    String mime, {
    bool withLength = true,
  }) => {
    'itag': itag,
    'url': url,
    'mimeType': mime,
    'bitrate': itag == 137 ? 2500000 : 130000,
    if (itag == 137) ...{
      'width': 1920,
      'height': 1080,
      'fps': 30,
      'qualityLabel': '1080p',
      'quality': 'hd1080',
    },
    if (withLength) 'contentLength': '${itag == 137 ? _videoBytes : _audioBytes}',
    'lastModified': '1170000000000000',
    'approxDurationMs': '600000',
  };

  String get _playerResponse => jsonEncode({
    'playabilityStatus': {'status': 'OK'},
    'videoDetails': {
      'videoId': _videoId,
      'title': 'Me at the zoo',
      'author': 'jawed',
      'lengthSeconds': '600',
    },
    'streamingData': {
      'adaptiveFormats': [
        _format(137, _videoUrl, 'video/mp4; codecs="avc1.640028"'),
        _format(
          140,
          _audioUrl,
          'audio/mp4; codecs="mp4a.40.2"',
          withLength: !audioWithoutContentLength,
        ),
      ],
    },
  });

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final range = request.headers['range'] ?? request.headers['Range'];
    requests.add((
      method: request.method,
      url: request.url,
      range: range,
    ));
    lastRequest = request is http.Request ? request : null;
    if (request.url.host.endsWith('googlevideo.com')) {
      return _googleVideo(request.method, range, request.url);
    }
    final body = utf8.encode(_playerResponse);
    return http.StreamedResponse(
      Stream.value(body),
      200,
      headers: {'content-type': 'application/json'},
      request: request,
      contentLength: body.length,
    );
  }

  set alwaysForbidden(bool value) => _alwaysForbidden = value;
  bool _alwaysForbidden = false;

  http.StreamedResponse _googleVideo(String method, String? range, Uri url) {
    if (_alwaysForbidden || method != 'GET' || range == null) {
      return http.StreamedResponse(
        const Stream.empty(),
        403,
        headers: {'content-length': '0'},
        request: http.Request(method, url),
      );
    }
    if (range != 'bytes=0-0') {
      throw StateError('unexpected range probe: $range');
    }
    final total = url.queryParameters['itag'] == '137' ? _videoBytes : _audioBytes;
    return http.StreamedResponse(
      Stream.value(Uint8List.fromList([0x00])),
      206,
      headers: {
        'content-range': 'bytes 0-0/$total',
        'content-length': '1',
      },
      request: http.Request(method, url),
      contentLength: 1,
    );
  }

  @override
  void close() {}
}

/// Answers every GET with the whole body, ignoring `Range`.
class _RangeIgnoringServer extends BaseClient {
  int chunksPulled = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    Stream<List<int>> body() async* {
      for (var i = 0; i < 16; i++) {
        chunksPulled++;
        yield Uint8List(64 * 1024);
      }
    }

    return http.StreamedResponse(
      body(),
      200,
      headers: {'content-length': '${16 * 64 * 1024}'},
      request: request,
      contentLength: 16 * 64 * 1024,
    );
  }

  @override
  void close() {}
}

void main() {
  group('RangedHeadHttpClient', () {
    test('head() probes with a one-byte ranged GET and reports the total', () async {
      final fake = _FakeYouTube();
      final client = RangedHeadHttpClient(fake);

      final response = await client.head(Uri.parse(_videoUrl));

      expect(response.statusCode, 200);
      expect(response.headers['content-length'], '$_videoBytes');
      expect(response.headers['content-range'], isNull);
      expect(fake.requests, hasLength(1));
      expect(fake.requests.single.method, 'GET');
      expect(fake.requests.single.range, 'bytes=0-0');
      expect(response.bodyBytes, hasLength(1));
    });

    test('head() still reports a stream that is really forbidden', () async {
      final client = RangedHeadHttpClient(
        _FakeYouTube()..alwaysForbidden = true,
      );

      final response = await client.head(Uri.parse(_videoUrl));

      expect(response.statusCode, 403);
    });

    test('head() keeps the HEAD default headers on the probe', () async {
      final fake = _FakeYouTube();
      final client = RangedHeadHttpClient(fake);

      await client.head(Uri.parse(_videoUrl), headers: {'x-probe': '1'});

      final sent = fake.lastRequest!;
      expect(sent.method, 'GET');
      expect(sent.headers['user-agent'], isNotEmpty);
      expect(sent.headers['x-probe'], '1');
      expect(sent.headers['range'], 'bytes=0-0');
      expect(sent.url, Uri.parse(_videoUrl));
    });

    test('non-HEAD requests are forwarded unchanged', () async {
      final fake = _FakeYouTube();
      final client = RangedHeadHttpClient(fake);

      final response = await client.post(
        Uri.parse('https://www.youtube.com/youtubei/v1/player'),
        headers: {'x-a': 'b'},
        body: '{"videoId":"$_videoId"}',
      );

      expect(response.statusCode, 200);
      expect(jsonDecode(response.body)['playabilityStatus']['status'], 'OK');
      final sent = fake.lastRequest!;
      expect(sent.method, 'POST');
      expect(sent.headers['range'], isNull);
      expect(sent.headers['x-a'], 'b');
      expect(sent.body, '{"videoId":"$_videoId"}');
    });

    test('head() does not download the body when the server ignores Range', () async {
      final server = _RangeIgnoringServer();
      final client = RangedHeadHttpClient(server);

      final response = await client.head(Uri.parse(_videoUrl));

      expect(response.statusCode, 200);
      expect(response.headers['content-length'], '${16 * 64 * 1024}');
      expect(server.chunksPulled, lessThanOrEqualTo(2));
      expect(response.bodyBytes.length, lessThanOrEqualTo(2 * 64 * 1024));
    });
  });

  group('getManifest against a googlevideo that refuses HEAD', () {
    test('the plain library client reproduces the 403 failure', () async {
      final youtube = YoutubeExplode(httpClient: YoutubeHttpClient(_FakeYouTube()));

      await expectLater(
        youtube.videos.streamsClient.getManifest(
          _videoId,
          ytClients: [YoutubeApiClient.androidSdkless],
          requireWatchPage: false,
        ),
        throwsA(
          isA<YoutubeExplodeException>().having(
            (e) => e.message,
            'message',
            'Video $_videoId returned 403 (stream: 137)',
          ),
        ),
      );
    });

    test('the ranged-probe client returns the same streams', () async {
      final fake = _FakeYouTube();
      final youtube = YoutubeExplode(httpClient: RangedHeadHttpClient(fake));

      final manifest = await youtube.videos.streamsClient.getManifest(
        _videoId,
        ytClients: [YoutubeApiClient.androidSdkless],
        requireWatchPage: false,
      );

      expect(manifest.videoOnly.single.tag, 137);
      expect(manifest.videoOnly.single.size.totalBytes, _videoBytes);
      expect(manifest.audioOnly.single.tag, 140);
      expect(
        fake.requests.where((r) => r.method == 'HEAD'),
        isEmpty,
        reason: 'no HEAD must reach googlevideo',
      );
    });

    test('a format without contentLength gets its size from content-range', () async {
      final fake = _FakeYouTube(audioWithoutContentLength: true);
      final youtube = YoutubeExplode(httpClient: RangedHeadHttpClient(fake));

      final manifest = await youtube.videos.streamsClient.getManifest(
        _videoId,
        ytClients: [YoutubeApiClient.androidSdkless],
        requireWatchPage: false,
      );

      expect(manifest.audioOnly.single.tag, 140);
      expect(manifest.audioOnly.single.size.totalBytes, _audioBytes);
    });
  });
}
