import 'dart:convert';
import 'dart:io';

import 'package:expeditus/src/services/dlna/media_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Reply {
  _Reply(this.status, this.body, this.headers);

  final int status;
  final List<int> body;
  final HttpHeaders headers;
}

Future<_Reply> _get(Uri uri, {String method = 'GET', String? range}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, uri);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final body = <int>[];
    await for (final chunk in response) {
      body.addAll(chunk);
    }
    return _Reply(response.statusCode, body, response.headers);
  } finally {
    client.close(force: true);
  }
}

void main() {
  late MediaServer server;
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('expeditus_media_');
    server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
    );
    await server.start();
  });

  tearDown(() async {
    await server.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('serve un file locale con HEAD e Range', () async {
    final bytes = List<int>.generate(100, (index) => index);
    final file = File(p.join(temp.path, 'video.mp4'));
    await file.writeAsBytes(bytes);

    final uri = await server.publishFile(file, contentType: 'video/mp4');
    expect(uri.path, endsWith('.mp4'));

    final head = await _get(uri, method: 'HEAD');
    expect(head.status, 200);
    expect(head.headers.value(HttpHeaders.contentLengthHeader), '100');
    expect(head.headers.contentType?.mimeType, 'video/mp4');
    expect(head.body, isEmpty);

    final partial = await _get(uri, range: 'bytes=10-19');
    expect(partial.status, 206);
    expect(
      partial.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 10-19/100',
    );
    expect(partial.body, bytes.sublist(10, 20));

    final invalid = await _get(uri, range: 'bytes=100-200');
    expect(invalid.status, 416);
    expect(
      invalid.headers.value(HttpHeaders.contentRangeHeader),
      'bytes */100',
    );
  });

  test('risponde 404 per token sconosciuti e consente il riavvio', () async {
    final missing = await _get(server.baseUri.resolve('/media/nope.mp4'));
    expect(missing.status, 404);

    await server.close();
    expect(server.isRunning, isFalse);
    await server.start();
    expect(server.isRunning, isTrue);

    final file = File(p.join(temp.path, 'again.mp4'));
    await file.writeAsBytes([1, 2, 3]);
    final uri = await server.publishFile(file, contentType: 'video/mp4');
    expect((await _get(uri)).body, [1, 2, 3]);
  });

  test('inoltra lo stream remoto e il Range', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final payload = List<int>.generate(50, (index) => index + 1);
    upstream.listen((request) async {
      final header = request.headers.value(HttpHeaders.rangeHeader);
      if (header == 'bytes=5-14') {
        request.response.statusCode = 206;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 5-14/50',
        );
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'video/mp4',
        );
        request.response.contentLength = 10;
        request.response.add(payload.sublist(5, 15));
      } else {
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'video/mp4',
        );
        request.response.contentLength = payload.length;
        request.response.add(payload);
      }
      await request.response.close();
    });

    final source = Uri.parse('http://127.0.0.1:${upstream.port}/video.mp4');
    final uri = await server.publishRemote(source, contentType: 'video/mp4');

    final head = await _get(uri, method: 'HEAD');
    expect(head.status, 200);
    expect(head.headers.value(HttpHeaders.contentLengthHeader), '50');
    expect(head.body, isEmpty);

    final partial = await _get(uri, range: 'bytes=5-14');
    expect(partial.status, 206);
    expect(
      partial.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 5-14/50',
    );
    expect(partial.body, payload.sublist(5, 15));
  });

  test('riscrive le playlist HLS e proxa varianti e segmenti', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      switch (request.uri.path) {
        case '/master.m3u8':
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/vnd.apple.mpegurl',
          );
          response.write(
            '#EXTM3U\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=800000\n'
            'child.m3u8\n',
          );
        case '/child.m3u8':
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/vnd.apple.mpegurl',
          );
          response.write(
            '#EXTM3U\n'
            '#EXT-X-TARGETDURATION:1\n'
            '#EXTINF:1.0,\n'
            'seg.ts\n'
            '#EXT-X-ENDLIST\n',
          );
        case '/seg.ts':
          response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
          response.add([9, 8, 7]);
          break;
        default:
          response.statusCode = 404;
      }
      await response.close();
    });

    final master = Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8');
    final local = await server.publishRemote(
      master,
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
    );

    final masterReply = await _get(local);
    expect(masterReply.status, 200);
    final masterText = String.fromCharCodes(masterReply.body);
    expect(masterText, contains('${server.baseUri}/media/'));
    expect(masterText, isNot(contains('127.0.0.1:${upstream.port}')));

    final playlistUrl = Uri.parse(
      masterText
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final childReply = await _get(playlistUrl);
    final childText = String.fromCharCodes(childReply.body);
    expect(childText, contains('#EXTM3U'));
    expect(childText, isNot(contains('seg.ts')));

    final segmentUrl = Uri.parse(
      childText
          .split('\n')
          .map((line) => line.trim())
          .firstWhere((line) => line.isNotEmpty && !line.startsWith('#')),
    );
    final segmentReply = await _get(segmentUrl);
    expect(segmentReply.status, 200);
    expect(segmentReply.body, [9, 8, 7]);
  });

  test('un tetto di banda pubblica solo la rendition scelta', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requested = <String>[];
    upstream.listen((request) async {
      requested.add(request.uri.path);
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano",'
          'DEFAULT=YES,AUTOSELECT=YES\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=426x240,AUDIO="140"\n'
          'low.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=854x480,AUDIO="140"\n'
          'mid.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=7200000,RESOLUTION=1920x1080,AUDIO="140"\n'
          'high.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 4000000,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    final variants = text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .toList();
    // Exactly one rendition: older libmpv plays the largest picture it finds
    // in the master, so no other rendition (or bigger picture) is published.
    expect(variants, hasLength(1));
    expect(text, contains('BANDWIDTH=1200000'));
    expect(text, isNot(contains('BANDWIDTH=300000')));
    expect(text, isNot(contains('BANDWIDTH=7200000')));
    expect(text, contains('#EXT-X-MEDIA'));

    await _get(Uri.parse(variants.single));
    expect(requested, contains('/mid.m3u8'));
    expect(requested, isNot(contains('/low.m3u8')));
    expect(requested, isNot(contains('/high.m3u8')));
  });

  test('un tetto di banda lascia un solo gruppo audio', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="139",NAME="Low",'
          'DEFAULT=YES,AUTOSELECT=YES\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="High",'
          'DEFAULT=YES,AUTOSELECT=YES\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=395075,RESOLUTION=426x240,AUDIO="139"\n'
          'low.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,AUDIO="140"\n'
          'high.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 4000000,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    final audioLines = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audioLines, hasLength(1));
    expect(audioLines.single, contains('GROUP-ID="140"'));
    expect(audioLines.single, contains('DEFAULT=YES'));
    expect(text, contains('AUDIO="140"'));
    expect(text, isNot(contains('GROUP-ID="139"')));
  });

  test('sotto ogni variante il master tiene la più leggera', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\n'
          'mid.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720\n'
          'high.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 100000,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    final variants = text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .toList();
    expect(
      variants,
      hasLength(1),
      reason: 'sotto ogni variante resta la più leggera',
    );
    expect(text, contains('BANDWIDTH=800000'));
    expect(text, isNot(contains('BANDWIDTH=3000000')));
  });

  test('non pubblica una rendition con immagine più grande', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=415677,RESOLUTION=426x240,AUDIO="234"\n'
          'v240.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=681898,RESOLUTION=640x360,AUDIO="234"\n'
          'v360.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=673773,RESOLUTION=854x480,AUDIO="234"\n'
          'v480.m3u8\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",NAME="Italiano",'
          'DEFAULT=NO,AUTOSELECT=YES\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
      preferredAudioLanguage: 'it',
    );
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 681898,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    // mpv 0.36 plays the largest picture in the master: the 480p rendition
    // has a lower bitrate but a bigger picture and must not be published.
    expect(text, contains('RESOLUTION=640x360'));
    expect(text, isNot(contains('RESOLUTION=426x240')));
    expect(text, isNot(contains('RESOLUTION=854x480')));
  });

  test('la stessa playlist non viene riscaricata a ogni richiesta', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    var masterRequests = 0;
    upstream.listen((request) async {
      masterRequests++;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      request.response.write(
        '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000\n'
        'child.m3u8\n',
      );
      await request.response.close();
    });

    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 1000000,
    );
    final first = String.fromCharCodes((await _get(local)).body);
    final second = String.fromCharCodes((await _get(local)).body);
    expect(second, first);
    expect(masterRequests, 1, reason: 'la seconda richiesta usa la cache');
  });

  test('tra due lingue nella stessa group sceglie quella dell\'app', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requested = <String>[];
    upstream.listen((request) async {
      requested.add(request.uri.path);
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
          'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="orig.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
          'AUDIO="234"\n'
          'video.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
      preferredAudioLanguage: 'it',
    );
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 4000000,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    final audio = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audio, hasLength(1));
    expect(audio.single, contains('LANGUAGE="it"'));
    expect(audio.single, contains('DEFAULT=YES'));
    expect(text, isNot(contains('dubbed-auto')));
    expect(text, contains('AUDIO="234"'));

    final audioUri = RegExp(r'URI="([^"]*)"')
        .firstMatch(audio.single)!
        .group(1)!;
    await _get(Uri.parse(audioUri));
    expect(requested, contains('/orig.m3u8'));
    expect(requested, isNot(contains('/dub.m3u8')));
  });

  test('senza LANGUAGE riconosce l\'originale dal URI', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requested = <String>[];
    upstream.listen((request) async {
      requested.add(request.uri.path);
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="Default",'
          'DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub.m3u8?sgoap=clen%3D1%3Bxtags%3Dacont%3Ddubbed-auto:lang%3Den-US"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="Default",'
          'DEFAULT=NO,AUTOSELECT=YES,'
          'URI="orig.m3u8?sgoap=clen%3D1%3Bxtags%3Dacont%3Doriginal:lang%3Dit"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,'
          'AUDIO="233"\n'
          'video.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
      preferredAudioLanguage: 'it',
    );
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 1000000,
    );
    final text = String.fromCharCodes((await _get(local)).body);
    final audio = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audio, hasLength(1));
    expect(audio.single, contains('DEFAULT=YES'));
    final audioUri = RegExp(r'URI="([^"]*)"')
        .firstMatch(audio.single)!
        .group(1)!;
    await _get(Uri.parse(audioUri));
    expect(requested, contains('/orig.m3u8'));
    expect(requested, isNot(contains('/dub.m3u8')));
  });

  test('la traccia audio originale diventa quella predefinita', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    // The tags are base64 of the YouTube metadata; the dubbed one has
    // `dubbed-auto`, the original one `original`.
    final dubbed = base64.encode(utf8.encode('acont=dubbed-auto'));
    final original = base64.encode(utf8.encode('acont=original'));
    upstream.listen((request) async {
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      response.write(
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",LANGUAGE="en-US",'
        'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
        'YT-EXT-XTAGS="$dubbed"\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
        'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
        'YT-EXT-XTAGS="$original"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO="234"\n'
        'child.m3u8\n',
      );
      await response.close();
    });

    final server = MediaServer(preferredAudioLanguage: 'it');
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      loopback: true,
    );

    final text = String.fromCharCodes((await _get(local)).body);
    final audioLines = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audioLines, hasLength(2));
    expect(audioLines[0], contains('DEFAULT=NO'));
    expect(audioLines[0], contains('dubbed-auto'));
    expect(audioLines[1], contains('DEFAULT=YES'));
    expect(audioLines[1], contains('Italiano - original'));
  });

  test(
    'la traccia audio della pubblicazione vince sulla lingua del server',
    () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      final requested = <String>[];
      upstream.listen((request) async {
        requested.add(request.uri.path);
        final response = request.response;
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl',
        );
        if (request.uri.path == '/master.m3u8') {
          response.write(
            '#EXTM3U\n'
            '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",LANGUAGE="en-US",'
            'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
            'URI="dub.m3u8"\n'
            '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
            'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
            'URI="orig.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
            'AUDIO="234"\n'
            'video.m3u8\n',
          );
        } else {
          response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
        }
        await response.close();
      });

      final server = MediaServer(
        addressProvider: () async => InternetAddress.loopbackIPv4,
        preferredAudioLanguage: 'it',
      );
      addTearDown(server.close);
      final local = await server.publishRemote(
        Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
        contentType: 'application/vnd.apple.mpegurl',
        playlist: true,
        maxVariantBitrate: 4000000,
        audioTrack: 'en-US',
      );

      final text = String.fromCharCodes((await _get(local)).body);
      final audio = text
          .split('\n')
          .where((line) => line.startsWith('#EXT-X-MEDIA'))
          .toList();
      expect(audio, hasLength(1));
      expect(audio.single, contains('LANGUAGE="en-US"'));
      expect(audio.single, contains('DEFAULT=YES'));
      // The variant follows the selected track's group, not its original one.
      expect(text, contains('AUDIO="233"'));
      expect(text, isNot(contains('AUDIO="234"')));

      final audioUri = RegExp(r'URI="([^"]*)"')
          .firstMatch(audio.single)!
          .group(1)!;
      await _get(Uri.parse(audioUri));
      expect(requested, contains('/dub.m3u8'));
      expect(requested, isNot(contains('/orig.m3u8')));
    },
  );

  test(
    'senza tetto di banda la traccia scelta diventa la predefinita',
    () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      upstream.listen((request) async {
        final response = request.response;
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl',
        );
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
          'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO="234"\n'
          'child.m3u8\n',
        );
        await response.close();
      });

      final server = MediaServer(
        addressProvider: () async => InternetAddress.loopbackIPv4,
        preferredAudioLanguage: 'it',
      );
      addTearDown(server.close);
      final local = await server.publishRemote(
        Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
        contentType: 'application/vnd.apple.mpegurl',
        playlist: true,
        audioTrack: 'en-US',
      );

      final text = String.fromCharCodes((await _get(local)).body);
      final audio = text
          .split('\n')
          .where((line) => line.startsWith('#EXT-X-MEDIA'))
          .toList();
      expect(audio, hasLength(2));
      expect(audio[0], contains('LANGUAGE="en-US"'));
      expect(audio[0], contains('DEFAULT=YES'));
      expect(audio[1], contains('LANGUAGE="it"'));
      expect(audio[1], contains('DEFAULT=NO'));
    },
  );
}
