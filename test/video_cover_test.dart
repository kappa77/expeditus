import 'dart:convert';
import 'dart:io';

import 'package:expeditus/src/models.dart';
import 'package:expeditus/src/services/cover_cache.dart';
import 'package:expeditus/src/ui/video_cover.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// A 1x1 PNG, so `Image.file` can decode a real cover in the test.
final _pngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/'
  'q842iQAAAABJRU5ErkJggg==',
);

final _video = VideoItem(
  id: 'video-1',
  channelId: 'channel-1',
  channelTitle: 'Canale',
  title: 'Titolo',
  description: '',
  publishedAt: 0,
);

/// Answers without touching the disk: real I/O inside a widget test would need
/// the real event loop, and the widget only has to render what the cache says.
class _FakeCache extends CoverCache {
  _FakeCache({this.file, this.fail = false});

  final File? file;
  final bool fail;
  int ensureCalls = 0;

  @override
  Future<File?> local(String id) async => fail ? null : file;

  @override
  Future<File?> ensure(String id, String url) async {
    ensureCalls++;
    if (fail) throw http.ClientException('rete assente');
    return file;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late File coverFile;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('expeditus_cover_widget_');
    coverFile = File('${temp.path}/video-1.jpg');
    await coverFile.writeAsBytes(_pngBytes);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<void> pumpCover(
    WidgetTester tester,
    CoverCache cache, {
    VideoItem? video,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 160,
              height: 90,
              child: VideoCover(cache: cache, video: video ?? _video),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('senza copertina in cache mostra la piastrella segnaposto', (
    tester,
  ) async {
    final cache = _FakeCache();

    await pumpCover(tester, cache);

    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(cache.ensureCalls, 1);
  });

  testWidgets('con la copertina in cache mostra l immagine', (tester) async {
    final cache = _FakeCache(file: coverFile);

    await pumpCover(tester, cache);

    expect(find.byType(Image), findsOneWidget);
    expect(find.byIcon(Icons.movie_outlined), findsNothing);
    expect(cache.ensureCalls, 0);
  });

  testWidgets('un errore di download non rompe il widget', (tester) async {
    final cache = _FakeCache(fail: true);

    await pumpCover(tester, cache);

    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('un video locale non chiede la copertina alla rete', (
    tester,
  ) async {
    final cache = _FakeCache();
    final local = VideoItem(
      id: 'local-1',
      channelId: 'local',
      channelTitle: 'Video locale',
      title: 'Film',
      description: '',
      publishedAt: 0,
      localPath: '${temp.path}/film.mp4',
      source: 'local',
    );

    await pumpCover(tester, cache, video: local);

    expect(cache.ensureCalls, 0);
    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
  });
}
