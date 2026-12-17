import 'dart:convert';

import 'package:expeditus/src/services/visionos_hls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _masterUrl = 'https://cdn.test/master.m3u8';

const _master =
    '#EXTM3U\n'
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano",'
    'DEFAULT=YES,AUTOSELECT=YES\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=395075,RESOLUTION=426x240,'
    'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
    'v240.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=818057,RESOLUTION=640x360,'
    'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
    'v360.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
    'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
    'v720.m3u8\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=7206106,RESOLUTION=1920x1080,'
    'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
    'v1080.m3u8\n';

/// A variant playlist padded to roughly 100 KiB, the size of the real ones.
final _playlist = StringBuffer('#EXTM3U\n#EXT-X-TARGETDURATION:5\n')
  ..write('#EXTINF:5.0,\nseg.ts\n#EXT-X-ENDLIST\n')
  ..write('${'#' * 80}\n' * 1300);

const _watchPage =
    '<html>"INNERTUBE_API_KEY":"test-key","VISITOR_DATA":"visitor"</html>';

final _playerJson = jsonEncode({
  'streamingData': {
    'hlsManifestUrl': _masterUrl,
    'adaptiveFormats': [
      {'mimeType': 'video/mp4', 'height': 1080},
    ],
  },
});

class _FakeNetwork {
  _FakeNetwork({
    required this.masterDelay,
    required this.playlistDelay,
    this.master = _master,
  });

  final Duration masterDelay;
  final Duration playlistDelay;
  final String master;
  DateTime now = DateTime(2026, 1, 1, 12);
  final requested = <String>[];
  Map<String, String> watchHeaders = const {};
  Map<String, dynamic> playerBody = const {};

  http.Client client() => MockClient((request) async {
    final path = request.url.path;
    requested.add(path);
    switch (path) {
      case '/watch':
        watchHeaders = request.headers;
        now = now.add(const Duration(milliseconds: 300));
        return http.Response(_watchPage, 200);
      case '/youtubei/v1/player':
        playerBody = jsonDecode(request.body) as Map<String, dynamic>;
        now = now.add(const Duration(milliseconds: 200));
        return http.Response(_playerJson, 200);
      case '/master.m3u8':
        now = now.add(masterDelay);
        return http.Response(
          master,
          200,
          headers: {'content-type': 'application/vnd.apple.mpegurl'},
        );
      default:
        now = now.add(playlistDelay);
        return http.Response(
          _playlist.toString(),
          200,
          headers: {'content-type': 'application/vnd.apple.mpegurl'},
        );
    }
  });
}

void main() {
  test(
    'senza lingua usa quella predefinita dell\'app, non l\'inglese',
    () async {
      final network = _FakeNetwork(
        masterDelay: const Duration(milliseconds: 30),
        playlistDelay: const Duration(milliseconds: 30),
      );
      final hls = VisionOsHls(
        client: network.client(),
        clock: () => network.now,
        speedCache: NetworkSpeedCache(),
      );
      addTearDown(hls.close);

      await hls.resolve('video');

      final client = (network.playerBody['context'] as Map)['client'] as Map;
      expect(client['hl'], 'it');
      expect(client['gl'], 'IT');
      expect(network.watchHeaders['accept-language'], 'it-IT,it;q=0.9');
    },
  );

  test('la lingua richiesta guida hl, gl e Accept-Language', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    await hls.resolve('video', languageCode: 'de');

    final client = (network.playerBody['context'] as Map)['client'] as Map;
    expect(client['hl'], 'de');
    expect(client['gl'], 'DE');
    expect(network.watchHeaders['accept-language'], 'de-DE,de;q=0.9');
  });

  test('preferisce H.264 alla stessa risoluzione di VP9', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano",'
          'DEFAULT=YES,AUTOSELECT=YES\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=805244,RESOLUTION=640x360,'
          'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
          'v360avc.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=924735,RESOLUTION=640x360,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v360vp9.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', maxHeight: 360);

    expect(stream!.hlsMaxBitrate, 805244);
    expect(stream.renditions.map((r) => r.height), [360]);
    expect(network.requested, contains('/v360avc.m3u8'));
    expect(network.requested, isNot(contains('/v360vp9.m3u8')));
  });

  test('sceglie la qualità misurata sulla banda disponibile', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 200),
      playlistDelay: const Duration(milliseconds: 800),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', languageCode: 'it');

    // ~100 KiB in one second is about 800 kbps: a 60% margin leaves 240p.
    expect(stream, isNotNull);
    expect(stream!.kind, 'hls');
    expect(stream.url.toString(), _masterUrl);
    expect(stream.quality, '240p · HLS');
    expect(stream.hlsMaxBitrate, 395075);
    // The probe reads the lightest playlist, not the heaviest.
    expect(network.requested, contains('/v240.m3u8'));
    expect(network.requested, isNot(contains('/v1080.m3u8')));
  });

  test(
    'non supera il tetto di risoluzione anche con banda abbondante',
    () async {
      final network = _FakeNetwork(
        masterDelay: const Duration(milliseconds: 30),
        playlistDelay: const Duration(milliseconds: 30),
      );
      final hls = VisionOsHls(
        client: network.client(),
        clock: () => network.now,
        speedCache: NetworkSpeedCache(),
      );
      addTearDown(hls.close);

      final stream = await hls.resolve('video', maxHeight: 720);

      expect(stream!.quality, '720p · HLS');
      expect(stream.hlsMaxBitrate, 3801024);
    },
  );

  test('senza tetto la banda abbondante prende il 1080p', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video');

    expect(stream!.quality, '1080p · HLS');
    expect(stream.hlsMaxBitrate, 7206106);
  });

  test('riusa la misura recente senza riprovare la rete', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 200),
      playlistDelay: const Duration(milliseconds: 800),
    );
    final cache = NetworkSpeedCache();
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: cache,
    );
    addTearDown(hls.close);

    final first = await hls.resolve('video');
    final variantFetches = network.requested
        .where((path) => path.startsWith('/v'))
        .length;
    final second = await hls.resolve('video');

    expect(second!.hlsMaxBitrate, first!.hlsMaxBitrate);
    expect(
      network.requested.where((path) => path.startsWith('/v')).length,
      variantFetches,
      reason: 'una misura recente non deve scaricare un\'altra playlist',
    );
  });
  test('elenca le rendition e segna quella attiva', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', maxHeight: 360);

    expect(stream!.renditions.map((r) => r.height), [240, 360, 720, 1080]);
    expect(stream.activeRenditionHeight, 360);
    expect(stream.quality, '360p · HLS');
  });

  test(
    'la rendition richiesta supera il tetto e non misura la banda',
    () async {
      final network = _FakeNetwork(
        masterDelay: const Duration(milliseconds: 30),
        playlistDelay: const Duration(milliseconds: 30),
      );
      final hls = VisionOsHls(
        client: network.client(),
        clock: () => network.now,
        speedCache: NetworkSpeedCache(),
      );
      addTearDown(hls.close);

      final stream = await hls.resolve(
        'video',
        maxHeight: 360,
        renditionHeight: 720,
      );

      expect(stream!.quality, '720p · HLS');
      expect(stream.hlsMaxBitrate, 3801024);
      expect(stream.activeRenditionHeight, 720);
      expect(network.requested.where((path) => path.startsWith('/v')), isEmpty);
    },
  );

  test('a parità di altezza la rendition esplicita preferisce H.264', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=805244,RESOLUTION=640x360,'
          'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
          'v360avc.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=924735,RESOLUTION=640x360,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v360vp9.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', renditionHeight: 360);

    expect(stream!.hlsMaxBitrate, 805244);
    expect(stream.activeRenditionHeight, 360);
  });

  test('un’altezza assente scende alla rendition più vicina sotto', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', renditionHeight: 480);

    expect(stream!.activeRenditionHeight, 360);
    expect(stream.quality, '360p · HLS');
  });

  test('elenca solo le altezze H.264, mai VP9 o AV1', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=805244,RESOLUTION=640x360,'
          'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
          'v360avc.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=924735,RESOLUTION=1280x720,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v720vp9.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080,'
          'CODECS="av01.0.08M.08,mp4a.40.2",AUDIO="140"\n'
          'v1080av1.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video');

    // 720p VP9 and 1080p AV1 are fragmented MP4 over HLS, which the local
    // segment server does not serve reliably: they are not selectable.
    expect(stream!.renditions.map((r) => r.height), [360]);
    expect(stream.quality, '360p · HLS');
  });

  test('senza H.264 non elenca rendition e resta sull’automatico', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano",'
          'DEFAULT=YES,AUTOSELECT=YES\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=818057,RESOLUTION=640x360,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v360vp9.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v720vp9.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve(
      'video',
      maxHeight: 360,
      renditionHeight: 720,
    );

    // No selectable H.264: no menu entries. The explicit height is ignored
    // and the previous automatic, measurement-based fallback still plays.
    expect(stream!.renditions, isEmpty);
    expect(stream.quality, '360p · HLS');
    expect(stream.activeRenditionHeight, 360);
    expect(stream.hlsMaxBitrate, 818057);
  });

  test('elenca le tracce audio e sceglie quella richiesta', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
          'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="orig.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="235",LANGUAGE="it",'
          'NAME="Italiano - doppiaggio",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub-it.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
          'AUDIO="234"\n'
          'v720.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', audioTrackKey: 'en-US');

    // The duplicate Italian rendition in group 235 is one menu entry.
    expect(stream!.audioTracks.map((track) => track.key), ['en-US', 'it']);
    expect(stream.activeAudioTrackKey, 'en-US');
    expect(stream.audioTracks.last.original, isTrue);
  });
}
