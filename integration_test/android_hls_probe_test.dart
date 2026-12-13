import 'dart:async';
import 'dart:io';

import 'package:expeditus/l10n/generated/app_localizations.dart';
import 'package:expeditus/src/data/database.dart';
import 'package:expeditus/src/models.dart';
import 'package:expeditus/src/services/resumable_player.dart';
import 'package:expeditus/src/services/stream_resolver.dart';
import 'package:expeditus/src/services/visionos_hls.dart';
import 'package:expeditus/src/services/video_chapters_service.dart';
import 'package:expeditus/src/state/app_state.dart';
import 'package:expeditus/src/theme.dart';
import 'package:expeditus/src/ui/player_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;

/// Live probe through the real player page: startup, the decoded resolution,
/// the +/-10 s buttons and a seek-bar jump. Run explicitly:
///
/// flutter test integration_test/android_hls_probe_test.dart -d DEVICE
const videoId = String.fromEnvironment(
  'PROBE_VIDEO_ID',
  defaultValue: 'aqz-KE-bpKQ',
);

/// Resolution cap: 0 means no cap (like desktop), negative means the page's
/// own default.
const probeMaxHeight = int.fromEnvironment(
  'PROBE_MAX_HEIGHT',
  defaultValue: -1,
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android: avvio e seek attraverso la pagina', (tester) async {
    MediaKit.ensureInitialized();
    await initializeDateFormatting('it_IT');
    final temp = await Directory.systemTemp.createTemp('expeditus_hls_');
    final db = AppDatabase(pathOverride: p.join(temp.path, 'probe.sqlite'));
    await db.open();
    const channel = Channel(id: 'hls-probe', title: 'HLS probe', addedAt: 1);
    final video = VideoItem(
      id: videoId,
      channelId: channel.id,
      channelTitle: channel.title,
      title: 'hls probe',
      description: '',
      publishedAt: 0,
      durationSeconds: null,
      progressSeconds: 0,
    );
    await db.upsertChannel(channel);
    await db.upsertVideo(video);
    final state = AppState(db, chapterService: _NoChapters());
    state.sponsorBlockEnabled = false;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await Future<void>.delayed(const Duration(seconds: 2));
      state.dispose();
      await db.close();
      await temp.delete(recursive: true);
    });

    if (const bool.fromEnvironment('PROBE_FORCE_FAST')) {
      // Pretend the link is fast: the bandwidth pick then takes the heaviest
      // rendition, the way it does on a desktop LAN.
      VisionOsHls.sharedSpeedCache.store(100000000, DateTime.now());
    }
    final resolver = StreamResolver(
      languageCode: 'it',
      visionOs: VisionOsHls(),
    );
    addTearDown(resolver.close);
    final startup = Stopwatch()..start();
    debugPrint('HLS_UI start epoch=${DateTime.now().millisecondsSinceEpoch}');
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('it'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: expeditusTheme(),
        home: PlayerPage(
          video: video,
          state: state,
          resolver: (id) {
            final watch = Stopwatch()..start();
            return resolver
                .resolveVideo(
                  id,
                  maxHeight: probeMaxHeight < 0 ? null : probeMaxHeight,
                )
                .then((stream) {
              debugPrint(
                'HLS_UI resolvedMs=${watch.elapsedMilliseconds} '
                'quality=${stream.quality} kind=${stream.kind} '
                'cap=${stream.hlsMaxBitrate}',
              );
              return stream;
            });
          },
        ),
      ),
    );
    await _waitFor(() => find.byType(Video).evaluate().isNotEmpty);
    final controller = tester
        .widget<Video>(find.byType(Video).first)
        .controller;
    final player = controller.player as ResumablePlayer;
    await controller.waitUntilFirstFrameRendered.timeout(
      const Duration(minutes: 2),
    );
    await _waitFor(() => (player.state.audioParams.sampleRate ?? 0) > 0);
    final audio = player.state.track.audio;
    debugPrint(
      'HLS_UI firstFrameMs=${startup.elapsedMilliseconds} '
      'decoded=${player.state.width}x${player.state.height} '
      'audio=${player.state.audioParams.sampleRate}Hz '
      '${player.state.audioParams.channels}ch '
      'track=${audio.title} lang=${audio.language} id=${audio.id} '
      'bitrate=${player.state.audioBitrate} '
      'position=${player.state.position}',
    );
    await _waitFor(() => player.state.duration > Duration.zero);
    final total = player.state.duration;
    debugPrint('HLS_UI duration=$total');

    Future<bool> seekByButton(String label, int taps) async {
      final before = player.position;
      final target = before + Duration(seconds: 10 * taps);
      final timer = Stopwatch()..start();
      for (var i = 0; i < taps; i++) {
        await tester.tap(find.byKey(const Key('seek-forward-button')));
        await tester.pump(const Duration(milliseconds: 400));
      }
      final landed = await _advanceWithin(tester, player, target);
      debugPrint(
        'HLS_UI $label taps=$taps before=$before target=$target '
        'landed=${player.position} after=${timer.elapsedMilliseconds}ms '
        'ok=$landed',
      );
      return landed;
    }

    final stepOk = await seekByButton('step+10x3', 3);

    // A step back first: a tap on the slider opens media_kit's overlay, which
    // would then swallow a footer button tap.
    final backTimer = Stopwatch()..start();
    final backTarget = player.position - const Duration(seconds: 10);
    await tester.tap(find.byKey(const Key('seek-back-button')));
    await tester.pump(const Duration(milliseconds: 500));
    debugPrint(
      'HLS_UI step-10 requested target=$backTarget '
      'wrapper=${player.position} raw=${player.state.position}',
    );
    final backOk = await _landedWithin(tester, player, backTarget);
    debugPrint(
      'HLS_UI step-10 target=$backTarget wrapper=${player.position} '
      'raw=${player.state.position} after=${backTimer.elapsedMilliseconds}ms '
      'ok=$backOk',
    );

    // Desktop controls use a progress bar, not a slider.
    if (find.byType(Slider).evaluate().isEmpty) {
      debugPrint('HLS_UI slider-not-present (desktop controls)');
      expect(stepOk, isTrue, reason: 'i tre scatti avanti devono attecchire');
      expect(backOk, isTrue, reason: 'lo scatto indietro deve attecchire');
      return;
    }
    final slider = find.byType(Slider).first;
    final box = tester.getRect(slider);
    const jumpFraction = 0.7;
    final jumpTimer = Stopwatch()..start();
    await tester.tapAt(
      Offset(box.left + box.width * jumpFraction, box.center.dy),
    );
    await tester.pump(const Duration(milliseconds: 500));
    // The slider has padding, so the fraction of the widget rect is not the
    // fraction of the media. The player knows the target it requested.
    final jumpTarget = player.position;
    debugPrint(
      'HLS_UI slider requested target=$jumpTarget '
      'wrapper=${player.position} raw=${player.state.position}',
    );
    final jumpOk = await _landedWithin(
      tester,
      player,
      jumpTarget,
      tolerance: const Duration(seconds: 20),
    );
    debugPrint(
      'HLS_UI slider-jump target=$jumpTarget wrapper=${player.position} '
      'raw=${player.state.position} after=${jumpTimer.elapsedMilliseconds}ms '
      'ok=$jumpOk',
    );

    expect(stepOk, isTrue, reason: 'i tre scatti avanti devono attecchire');
    expect(jumpOk, isTrue, reason: 'il salto con lo slider deve attecchire');
    expect(backOk, isTrue, reason: 'lo scatto indietro deve attecchire');
  });
}

/// Waits for the player to land near [target] and advance from there.
Future<bool> _landedWithin(
  WidgetTester tester,
  ResumablePlayer player,
  Duration target, {
  Duration tolerance = const Duration(seconds: 3),
  Duration limit = const Duration(seconds: 30),
}) async {
  final timer = Stopwatch()..start();
  while (timer.elapsed < limit) {
    final vector = (player.state.position - target).abs();
    if (vector <= tolerance &&
        player.state.playing &&
        !player.state.buffering) {
      return true;
    }
    await tester.pump(const Duration(milliseconds: 250));
  }
  return false;
}

Future<bool> _advanceWithin(
  WidgetTester tester,
  ResumablePlayer player,
  Duration target, {
  bool forward = true,
  Duration limit = const Duration(seconds: 60),
}) async {
  final timer = Stopwatch()..start();
  var advanced = false;
  while (timer.elapsed < limit) {
    final position = player.position;
    final atTarget = forward
        ? position >= target - const Duration(seconds: 1)
        : position <= target + const Duration(seconds: 2);
    if (atTarget) advanced = true;
    if (forward && position > target + const Duration(seconds: 1)) {
      return true;
    }
    if (!forward && advanced && position < target) return true;
    await tester.pump(const Duration(milliseconds: 250));
  }
  return advanced;
}

Future<void> _waitFor(bool Function() predicate) async {
  final timer = Stopwatch()..start();
  while (!predicate()) {
    if (timer.elapsed > const Duration(seconds: 90)) {
      throw TimeoutException('condition not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

class _NoChapters implements VideoChaptersProvider {
  @override
  Future<List<VideoChapter>> fetch(String videoId) async => const [];
  @override
  void close() {}
}
