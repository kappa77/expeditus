import 'dart:async';
import 'dart:io';

import 'package:expeditus/l10n/generated/app_localizations.dart';
import 'package:expeditus/src/data/database.dart';
import 'package:expeditus/src/models.dart';
import 'package:expeditus/src/services/resumable_player.dart';
import 'package:expeditus/src/services/stream_resolver.dart';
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

/// Long-playback probe. It samples the native player once per second and flags
/// the two failure modes seen in the field: the position jumping backwards
/// (the picture repeats) and the decoded picture freezing while the position
/// keeps advancing (audio continues, video does not).
///
/// flutter test integration_test/long_playback_probe_test.dart -d DEVICE
///   --dart-define=PROBE_VIDEO_ID=snW57g7dRCc --dart-define=PROBE_SECONDS=300
const videoId = String.fromEnvironment(
  'PROBE_VIDEO_ID',
  defaultValue: 'snW57g7dRCc',
);
const probeSeconds = int.fromEnvironment('PROBE_SECONDS', defaultValue: 300);
const probeMaxHeight = int.fromEnvironment('PROBE_MAX_HEIGHT', defaultValue: 0);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('long playback: position regression and frozen picture', (
    tester,
  ) async {
    MediaKit.ensureInitialized();
    await initializeDateFormatting('it_IT');
    final temp = await Directory.systemTemp.createTemp('expeditus_long_');
    final db = AppDatabase(pathOverride: p.join(temp.path, 'long.sqlite'));
    await db.open();
    const channel = Channel(id: 'long-probe', title: 'Long probe', addedAt: 1);
    final video = VideoItem(
      id: videoId,
      channelId: channel.id,
      channelTitle: channel.title,
      title: 'long probe $videoId',
      description: '',
      publishedAt: 0,
      durationSeconds: null,
      progressSeconds: 0,
    );
    await db.upsertChannel(channel);
    await db.upsertVideo(video);
    final state = AppState(db, chapterService: _NoChapters());
    state.sponsorBlockEnabled = false;
    final resolver = StreamResolver();
    var resolutions = 0;
    final qualities = <String>[];
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await Future<void>.delayed(const Duration(seconds: 2));
      resolver.close();
      state.dispose();
      await db.close();
      await temp.delete(recursive: true);
    });

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('it'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: expeditusTheme(),
        home: PlayerPage(
          video: video,
          state: state,
          initialMaxHeight: probeMaxHeight == 0 ? null : probeMaxHeight,
          onStreamResolved: (stream) {
            resolutions++;
            qualities.add(stream.quality);
            debugPrint('LPROBE resolve#$resolutions quality=${stream.quality} '
                'itag=${stream.url.queryParameters['itag']} '
                'kind=${stream.kind}');
          },
        ),
      ),
    );
    await _waitFor(() => find.byType(Video).evaluate().isNotEmpty);
    final player = tester
        .widget<Video>(find.byType(Video).first)
        .controller
        .player as ResumablePlayer;
    final native = player.platform! as NativePlayer;
    final errors = <String>[];
    player.stream.log.listen((log) {
      if (log.level == 'error' || log.level == 'fatal') {
        errors.add('${log.prefix}: ${log.text}');
      }
    });

    await _waitFor(
      () => player.state.position > const Duration(seconds: 1),
      timeout: const Duration(seconds: 60),
    );
    debugPrint('LPROBE started quality=${qualities.isEmpty ? '?' : qualities.last} '
        'decoded=${player.state.width}x${player.state.height}');

    Duration? previous;
    var backwardJumps = 0;
    var worstBackward = Duration.zero;
    var frameStall = 0;
    int? lastFrame;
    var lastFrameChangeAt = 0;
    final sw = Stopwatch()..start();

    for (var second = 1; second <= probeSeconds; second++) {
      await tester.pump(const Duration(seconds: 1));
      final position = player.state.position;
      int? frame;
      try {
        final raw = await native.getProperty('estimated-frame-number');
        frame = int.tryParse(raw);
      } on Object {
        frame = null;
      }
      final now = sw.elapsedMilliseconds;
      if (frame != null && frame != lastFrame) {
        lastFrame = frame;
        lastFrameChangeAt = now;
      }
      final pictureFrozen = lastFrame != null &&
          now - lastFrameChangeAt > 3000 &&
          player.state.playing &&
          !player.state.buffering;
      if (pictureFrozen) frameStall++;

      if (previous != null) {
        final delta = position - previous;
        if (delta < const Duration(seconds: -2)) {
          backwardJumps++;
          if (-delta > worstBackward) worstBackward = -delta;
          debugPrint('LPROBE BACKWARD t=${second}s from=$previous to=$position '
              'quality=${qualities.isEmpty ? '?' : qualities.last}');
        }
      }
      previous = position;
      if (second <= 30 || second % 10 == 0 || pictureFrozen) {
        final recovery = player.recovery.value;
        debugPrint('LPROBE t=${second}s pos=${position.inSeconds} '
            'frame=$frame frozen=${pictureFrozen ? 'YES' : 'no'} '
            'play=${player.state.playing} buf=${player.state.buffering} '
            'recovery=${recovery.phase.name}/${recovery.attempt} '
            'quality=${qualities.isEmpty ? '?' : qualities.last} '
            'backs=$backwardJumps stallS=$frameStall err=${errors.length}');
      }
      if (pictureFrozen && frameStall == 4) {
        debugPrint('LPROBE picture stuck for ${frameStall}s at $position '
            'errors=${errors.takeLast(6)}');
      }
    }

    debugPrint('LPROBE summary pos=${player.state.position.inSeconds} '
        'duration=${player.state.duration.inSeconds} '
        'backwardJumps=$backwardJumps worstBackward=${worstBackward.inSeconds}s '
        'frozenPictureSeconds=$frameStall qualityChanges=$resolutions '
        'qualities=${qualities.join(' -> ')} errors=${errors.length}');
    expect(backwardJumps, 0, reason: 'the picture must not repeat');
  }, timeout: const Timeout(Duration(minutes: 12)));
}

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 60),
}) async {
  final timer = Stopwatch()..start();
  while (!predicate()) {
    if (timer.elapsed > timeout) {
      throw TimeoutException('condition not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

extension<T> on List<T> {
  Iterable<T> takeLast(int n) => skip(length - n < 0 ? 0 : length - n);
}

class _NoChapters implements VideoChaptersProvider {
  @override
  Future<List<VideoChapter>> fetch(String videoId) async => const [];
  @override
  void close() {}
}
