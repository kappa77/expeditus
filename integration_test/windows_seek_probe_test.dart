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

/// Live seek probe for a stream whose signed URL serves only the first part of
/// the file. Bookmark jumps and +-10s steps inside that window must land and
/// resume without reopening the player. Run explicitly:
///
/// flutter test integration_test/windows_seek_probe_test.dart -d windows
const videoId = String.fromEnvironment(
  'PROBE_VIDEO_ID',
  defaultValue: 'GGBvvCvoW0U',
);

/// Optional resolution cap for the probe stream (0 = no cap).
const maxHeight = int.fromEnvironment('PROBE_MAX_HEIGHT', defaultValue: 0);

/// Forward skip used to test long jumps, in seconds (default ten minutes).
const skipSeconds = int.fromEnvironment(
  'PROBE_SKIP_SECONDS',
  defaultValue: 600,
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Windows: bookmark e step di seek su uno stream a finestra', (tester) async {
    MediaKit.ensureInitialized();
    await initializeDateFormatting('it_IT');
    final temp = await Directory.systemTemp.createTemp('expeditus_seek_');
    final db = AppDatabase(pathOverride: p.join(temp.path, 'seek.sqlite'));
    await db.open();
    const channel = Channel(id: 'seek', title: 'Seek', addedAt: 1);
    final video = VideoItem(
      id: videoId,
      channelId: channel.id,
      channelTitle: channel.title,
      title: 'seek $videoId',
      description: '',
      publishedAt: 0,
      durationSeconds: null,
      progressSeconds: 0,
    );
    await db.upsertChannel(channel);
    await db.upsertVideo(video);
    final state = AppState(db, chapterService: _NoChapters());
    state.sponsorBlockEnabled = false;
    final resolver = StreamResolver(languageCode: 'it', visionOs: VisionOsHls());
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
          resolver: (id) => resolver.resolveVideo(
            id,
            maxHeight: maxHeight == 0 ? null : maxHeight,
          ),
        ),
      ),
    );
    await _waitFor(() => find.byType(Video).evaluate().isNotEmpty);
    final player = tester
        .widget<Video>(find.byType(Video).first)
        .controller
        .player as ResumablePlayer;
    final errors = <String>[];
    player.stream.log.listen((log) {
      if (log.level == 'error' || log.level == 'fatal') {
        errors.add('${log.prefix}: ${log.text}');
      }
    });
    await _waitFor(
      () => player.state.position > const Duration(seconds: 1) &&
          player.state.duration > const Duration(seconds: 10),
    );
    final total = player.state.duration;
    debugPrint('SEEK total=$total maxHeight=$maxHeight');

    Future<bool> seekAndAdvance(
      Duration target,
      String label, {
      required bool forward,
    }) async {
      debugPrint('SEEK issue $label target=$target');
      unawaited(player.seek(target));
      final started = DateTime.now();
      var landed = false;
      while (DateTime.now().difference(started) <
          const Duration(seconds: 45)) {
        final pos = player.state.position;
        if (!landed) {
          final atTarget = forward
              ? pos >= target - const Duration(seconds: 1)
              : pos <= target + const Duration(seconds: 2);
          if (atTarget) {
            landed = true;
            debugPrint('SEEK landed $label pos=$pos');
          }
        } else if (pos > target + const Duration(seconds: 1)) {
          debugPrint('SEEK ok $label target=$target pos=$pos '
              'after=${DateTime.now().difference(started).inSeconds}s');
          return true;
        }
        await tester.pump(const Duration(milliseconds: 500));
      }
      debugPrint('SEEK FAIL $label target=$target pos=${player.state.position} '
          'errors=${errors.takeLast(8)}');
      return false;
    }

    // Bookmark and step seeks inside the reachable part must work.
    final bookmark = const Duration(seconds: 30);
    final okForward = await seekAndAdvance(bookmark, 'bookmark-30s', forward: true);
    final stepForward = player.state.position + const Duration(seconds: 10);
    final okStep = await seekAndAdvance(stepForward, 'step+10s', forward: true);
    final stepBack = player.state.position - const Duration(seconds: 20);
    final okBack = await seekAndAdvance(stepBack, 'step-20s', forward: false);
    final nearEnd = const Duration(seconds: 50);
    final okLate = await seekAndAdvance(nearEnd, 'bookmark-50s', forward: true);

    expect(okForward, isTrue, reason: 'salto bookmark');
    expect(okStep, isTrue, reason: 'step +10s');
    expect(okBack, isTrue, reason: 'step indietro');
    expect(okLate, isTrue, reason: 'bookmark vicino alla fine');

    // A long skip can point past what the signed URL can serve. Either the
    // player lands there or it surfaces a recoverable error; it must never
    // hang with a frozen position and no state change.
    final skipTarget =
        player.state.position + Duration(seconds: skipSeconds);
    final outcome = await _bigSkip(tester, player, skipTarget);
    debugPrint('SEEK skip ${skipSeconds}s -> $outcome at '
        '${player.state.position} (total=$total)');
    expect(
      outcome,
      isNot(_SkipOutcome.hung),
      reason: 'an unreachable skip must not hang the player',
    );
    expect(
      outcome,
      isNot(_SkipOutcome.teleported),
      reason: 'a seek must not jump to the end of the video',
    );
  }, timeout: const Timeout(Duration(minutes: 8)));
}

enum _SkipOutcome { advanced, refused, teleported, hung }

Future<_SkipOutcome> _bigSkip(
  WidgetTester tester,
  ResumablePlayer player,
  Duration target,
) async {
  debugPrint('SEEK issue skip-$target');
  unawaited(player.seek(target));
  final started = DateTime.now();
  var lastPosition = player.state.position;
  var lastChange = started;
  Duration? landedAt;
  var jumpedPast = false;
  while (DateTime.now().difference(started) < const Duration(minutes: 2)) {
    final position = player.state.position;
    if (landedAt == null) {
      final near =
          position >= target - const Duration(seconds: 3) &&
          position <= target + const Duration(seconds: 3);
      if (near) {
        landedAt = position;
        debugPrint('SEEK skip landed at $position');
      } else if (position > target + const Duration(seconds: 10)) {
        // libmpv fell back to the end of the file instead of the requested
        // position. The player may still recover at the target, so keep
        // watching before calling it a failure.
        jumpedPast = true;
      }
    } else if (position > landedAt + const Duration(seconds: 1)) {
      // Advancing a little at the target proves the seek played. A position
      // far past it means the demuxer fell back to the end of the file.
      if (position > target + const Duration(seconds: 10)) {
        jumpedPast = true;
      } else {
        return _SkipOutcome.advanced;
      }
    }
    if (position != lastPosition) {
      lastPosition = position;
      lastChange = DateTime.now();
    }
    if (player.recovery.value.phase == StreamRecoveryPhase.failed) {
      return _SkipOutcome.refused;
    }
    if (landedAt == null &&
        DateTime.now().difference(lastChange) > const Duration(seconds: 40)) {
      return _SkipOutcome.hung;
    }
    await tester.pump(const Duration(milliseconds: 500));
  }
  if (landedAt != null) return _SkipOutcome.refused;
  return jumpedPast ? _SkipOutcome.teleported : _SkipOutcome.hung;
}

Future<void> _waitFor(bool Function() predicate) async {
  final timer = Stopwatch()..start();
  while (!predicate()) {
    if (timer.elapsed > const Duration(seconds: 60)) {
      throw TimeoutException('condition not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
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
