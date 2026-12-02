import 'dart:io';

import 'package:expeditus/l10n/generated/app_localizations.dart';
import 'package:expeditus/src/models.dart';
import 'package:expeditus/src/services/cover_cache.dart';
import 'package:expeditus/src/ui/video_cover.dart';
import 'package:expeditus/src/ui/video_row.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Counts what the row asks the cache for without touching the disk: real I/O
/// never settles inside `testWidgets` without `runAsync`.
class _CountingCache extends CoverCache {
  int localCalls = 0;
  int ensureCalls = 0;

  @override
  Future<File?> local(String id) async {
    localCalls++;
    return null;
  }

  @override
  Future<File?> ensure(String id, String url) async {
    ensureCalls++;
    return null;
  }
}

VideoItem _video({String title = 'Titolo', bool local = false}) {
  return VideoItem(
    id: local ? 'local:v1' : 'v1',
    channelId: local ? 'local' : 'channel-1',
    channelTitle: 'Canale',
    title: title,
    description: 'Una descrizione',
    publishedAt: 1,
    source: local ? 'local' : 'rss',
    localPath: local ? 'C:/film.mp4' : null,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpRow(
    WidgetTester tester, {
    required bool showCovers,
    required CoverCache cache,
    VideoItem? video,
    double width = 900,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('it'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              child: VideoRow(
                video: video ?? _video(),
                selected: false,
                hideDescription: false,
                showCovers: showCovers,
                coverCache: cache,
                onTap: () {},
                onPlay: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('con le copertine accese la riga mostra cover e striscia', (
    tester,
  ) async {
    await pumpRow(tester, showCovers: true, cache: _CountingCache());

    expect(find.byKey(const ValueKey('video-cover-v1')), findsOneWidget);
    expect(find.byKey(const ValueKey('video-title-band-v1')), findsOneWidget);
    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
  });

  testWidgets('con le copertine spente la riga torna al testo', (tester) async {
    await pumpRow(tester, showCovers: false, cache: _CountingCache());

    expect(find.byKey(const ValueKey('video-cover-v1')), findsNothing);
    expect(find.byKey(const ValueKey('video-title-band-v1')), findsNothing);
    expect(find.byType(VideoCover), findsNothing);
  });

  testWidgets('anche i video locali hanno lo slot della copertina', (
    tester,
  ) async {
    final cache = _CountingCache();

    await pumpRow(
      tester,
      showCovers: true,
      cache: cache,
      video: _video(local: true),
    );

    expect(find.byKey(const ValueKey('video-cover-local:v1')), findsOneWidget);
    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
    expect(cache.ensureCalls, 0);
  });

  testWidgets('un titolo lungo in una finestra stretta non sborda', (
    tester,
  ) async {
    final longTitle = 'Un titolo molto lungo ' * 6;

    await pumpRow(
      tester,
      showCovers: true,
      cache: _CountingCache(),
      video: _video(title: longTitle),
      width: 320,
    );

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('video-title-band-v1')), findsOneWidget);
  });
}
