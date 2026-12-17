import 'package:expeditus/l10n/generated/app_localizations.dart';
import 'package:expeditus/src/services/stream_resolver.dart';
import 'package:expeditus/src/ui/player_stream_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _harness(Widget child) => MaterialApp(
  locale: const Locale('it'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: Scaffold(appBar: AppBar(actions: [child])),
);

void main() {
  testWidgets('la qualità mostra Auto e le altezze e riporta la scelta', (
    tester,
  ) async {
    int? selected;
    await tester.pumpWidget(
      _harness(
        PlayerQualityButton(
          renditions: const [
            StreamRendition(height: 240, bitrate: 300000),
            StreamRendition(height: 360, bitrate: 800000),
            StreamRendition(height: 720, bitrate: 3000000),
          ],
          selectedHeight: 360,
          busy: false,
          onSelected: (value) => selected = value,
        ),
      ),
    );

    expect(find.text('360p'), findsOneWidget);
    await tester.tap(find.byKey(const Key('quality-button')));
    await tester.pumpAndSettle();
    expect(find.text('Automatica'), findsOneWidget);
    await tester.tap(find.text('720p').last);
    await tester.pumpAndSettle();

    expect(selected, 720);
  });

  testWidgets('l’audio elenca le tracce, segna l’attiva e riporta la scelta', (
    tester,
  ) async {
    String? selected;
    await tester.pumpWidget(
      _harness(
        PlayerAudioButton(
          tracks: const [
            StreamAudioTrack(
              key: 'it',
              label: 'Italiano - original',
              language: 'it',
              original: true,
            ),
            StreamAudioTrack(
              key: 'en-US',
              label: 'American English - dubbed-auto',
              language: 'en-US',
            ),
          ],
          activeKey: 'it',
          busy: false,
          onSelected: (value) => selected = value,
        ),
      ),
    );

    expect(find.text('IT'), findsOneWidget);
    await tester.tap(find.byKey(const Key('audio-track-button')));
    await tester.pumpAndSettle();
    expect(find.text('Italiano - original'), findsOneWidget);
    expect(find.text('American English - dubbed-auto'), findsOneWidget);
    expect(find.text('Originale'), findsOneWidget);
    await tester.tap(find.text('American English - dubbed-auto'));
    await tester.pumpAndSettle();

    expect(selected, 'en-US');
  });

  testWidgets('con una sola opzione i pulsanti restano nascosti', (
    tester,
  ) async {
    await tester.pumpWidget(
      _harness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PlayerQualityButton(
              renditions: const [
                StreamRendition(height: 360, bitrate: 800000),
              ],
              selectedHeight: null,
              busy: false,
              onSelected: (_) {},
            ),
            PlayerAudioButton(
              tracks: const [
                StreamAudioTrack(key: 'it', label: 'Italiano'),
              ],
              activeKey: 'it',
              busy: false,
              onSelected: (_) {},
            ),
          ],
        ),
      ),
    );

    expect(find.byKey(const Key('quality-button')), findsNothing);
    expect(find.byKey(const Key('audio-track-button')), findsNothing);
  });
}
