import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models.dart';
import '../services/dlna/media_server.dart';
import '../services/loudness_analyzer.dart';
import '../services/playback_keep_alive.dart';
import '../services/resumable_player.dart';
import '../services/stream_playback_policy.dart';
import '../services/stream_proxy.dart';
import '../services/visionos_hls.dart';
import '../services/stream_resolver.dart';
import '../state/app_state.dart';
import '../state/cast_controller.dart';
import '../theme.dart';
import '../../l10n/generated/app_localizations.dart';
import '../util/cast_error_text.dart';
import '../util/format.dart';
import '../util/stream_choices.dart';
import '../util/l10n.dart';
import '../util/platform.dart';
import '../util/playback_rates.dart';
import '../util/seek_accumulator.dart';
import 'cast_dialog.dart';
import 'cast_waiting_cover.dart';
import 'player_stream_menu.dart';
import 'video_outline_dialog.dart';

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.video,
    required this.state,
    this.resolver,
    this.initialMaxHeight,
    this.onStreamResolved,
  });

  final VideoItem video;
  final AppState state;

  /// Injection point for tests. Defaults to the real YouTube extractor.
  final Future<ResolvedStream> Function(String videoId)? resolver;

  /// Starting rendition cap for probes. Production starts at the platform
  /// default and steps down when a stream cannot be served to the end.
  final int? initialMaxHeight;

  /// Reports each resolved stream, for live probes and diagnostics.
  final void Function(ResolvedStream stream)? onStreamResolved;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  late final ResumablePlayer _player;
  late final VideoController _controller;
  late final StreamResolver _streamResolver;
  late final StreamProxy _streamProxy;

  /// Highest rendition allowed for this playback. It only ever decreases, so a
  /// stream that fits replaces one that cannot be served to the end.
  int? _qualityCeiling;

  /// Serves HLS through loopback so the player never talks to googlevideo:
  /// the local server fetches the playlists and the segments itself.
  MediaServer? _hlsServer;

  /// Bytes the origin served before refusing. The best rendition this session
  /// can finish is the largest one that fits in it.
  int? _byteBudget;

  Timer? _budgetTimer;

  /// Smallest budget worth trying; below this nothing can be served.
  static const _minBudgetBytes = 64 * 1024;

  /// Last allowance measured by this process. The origin throttles ranges for
  /// every client, so starting from the previous measurement avoids the
  /// reopen that measuring it again would cost on the next video.
  static int? _learnedBudget;
  late final LoudnessAnalyzer _loudnessAnalyzer = LoudnessAnalyzer();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  List<SponsorSegment> _segments = const [];
  Duration? _duration;
  final ValueNotifier<Duration> _uiPosition = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration?> _uiDuration = ValueNotifier(null);
  late final Listenable _footerListenable = Listenable.merge([
    _uiPosition,
    _uiDuration,
  ]);
  bool _ready = false;
  late bool _watched = widget.video.isWatched;
  late bool _queued = widget.video.watchLater;
  DateTime _lastProgressSave = DateTime.fromMillisecondsSinceEpoch(0);
  int _videoEpoch = 0;
  String? _error;
  String? _errorDetails;
  String? _quality;
  int? _lastSkippedEndMs;
  bool _watchedSent = false;
  bool _speedMenuOpen = false;
  late double _rate;
  late final SeekAccumulator _seekAccumulator;
  List<VideoChapter> _chapters = const [];
  bool _chaptersLoaded = false;
  Uri? _mediaUri;
  String? _streamKind;
  String? _localPath;
  Uri? _externalAudioUri;
  String? _externalAudioLanguage;
  bool _castMuted = false;
  double _volumeBeforeCast = 100;
  String? _lastCastError;
  DateTime? _castStartedAt;
  bool _castInFlight = false;
  bool _resumeLocalWhenRemoteStarts = false;
  int _lastPersistedSeconds = -1;
  final Object _playbackKeepAliveToken = Object();
  bool _appInBackground = false;
  bool _opening = false;
  bool _retrying = false;
  Future<void>? _errorPause;
  int _normalizationEpoch = 0;
  double _normalizationGainDb = 0;

  /// Renditions and audio tracks of the current video, shown by the two
  /// app-bar buttons.
  List<StreamRendition> _renditions = const [];
  List<StreamAudioTrack> _audioTracks = const [];

  /// Explicit height chosen by the viewer; null is the automatic choice.
  int? _selectedRenditionHeight;

  /// Explicit audio key chosen by the viewer; null follows the application
  /// language and the original-track rule.
  String? _selectedAudioTrackKey;

  /// Audio key the resolver actually honoured.
  String? _activeAudioTrackKey;
  bool _switchingStream = false;

  @override
  void initState() {
    super.initState();
    MediaKit.ensureInitialized();
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleGlobalKey);
    _streamResolver = StreamResolver(
      languageCode: _preferredAudioLanguage(),
      // HLS from the visionOS client is not throttled like progressive URLs.
      visionOs: VisionOsHls(),
    );
    // A rendition whose signed URL cannot serve the whole video makes the
    // stream stop part way; each exhaustion steps down to a smaller one.
    _qualityCeiling = widget.initialMaxHeight ?? 360;
    _byteBudget = _learnedBudget;
    _streamProxy = StreamProxy(
      onLog: (message) {
        // Debug-only: field builds have no logging, and stream windows are the
        // hardest thing to diagnose from a bug report.
        assert(() {
          debugPrint('StreamProxy: $message');
          return true;
        }());
      },
    );
    _player = ResumablePlayer(
      configuration: PlayerConfiguration(
        // StreamPlaybackPolicy refines these limits for forward and backward
        // caches separately before the first media is opened.
        bufferSize: (isAndroid ? 24 : 64) * 1024 * 1024,
      ),
      playbackPolicy: StreamPlaybackPolicy(android: isAndroid),
      refreshMedia: _refreshMedia,
      onRefreshError: _showPlaybackError,
      onRenditionUnusable: _onRenditionUnusable,
      // Playback continues while the app is backgrounded. The page only
      // stops the player when it is disposed, when the user pauses, or when
      // the stream cannot be recovered.
      canPlay: () => mounted,
      canRefresh: () =>
          !widget.state.castController.isCasting && _localPath == null,
    );
    // One controller per player: each controller registers native resources
    // and listeners that are released only when the player is disposed.
    _controller = VideoController(_player);
    _rate = _initialPlaybackRate();
    _seekAccumulator = SeekAccumulator(
      debounce: const Duration(milliseconds: 300),
      onSeek: (target) {
        if (!mounted) return;
        setState(() {});
        unawaited(_player.seek(target));
        final cast = widget.state.castController;
        if (cast.isCasting && _castMuted) {
          unawaited(cast.seekTo(target));
        }
      },
    );

    _subscriptions.add(_player.stream.position.listen(_onPosition));
    _subscriptions.add(
      _player.stream.duration.listen((value) {
        if (!mounted || value <= Duration.zero) return;
        _duration = value;
        _uiDuration.value = value;
      }),
    );
    _subscriptions.add(
      _player.stream.completed.listen((completed) {
        if (!completed || _player.isOpening) return;
        // A stream error can end the media early. Only a completion close to
        // the known duration should mark the video as watched.
        final total = _duration;
        if (total != null &&
            total > const Duration(seconds: 1) &&
            _playbackPosition < total - const Duration(seconds: 3)) {
          return;
        }
        _markWatched();
        unawaited(PlaybackKeepAlive.end(_playbackKeepAliveToken));
      }),
    );
    // Persist the exact position as soon as playback stops, so pausing and
    // leaving the app never loses the last few seconds.
    _subscriptions.add(
      _player.stream.playing.listen((playing) {
        if (!playing && _ready && !_player.isOpening) {
          unawaited(_persistProgress());
        }
      }),
    );
    _uiPosition.value = Duration.zero;
    _uiDuration.value = null;
    _lastProgressSave = DateTime.now();
    _player.recovery.addListener(_onRecoveryChanged);
    _budgetTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _checkStreamBudget(),
    );
    _subscriptions.add(
      _player.stream.playing.listen((playing) {
        final startedAt = _castStartedAt;
        // Ignore the event produced by the player opening right before the
        // first cast: the renderer is already starting on its own.
        if (startedAt != null &&
            DateTime.now().difference(startedAt) <
                const Duration(milliseconds: 1500)) {
          return;
        }
        final cast = widget.state.castController;
        if (cast.isCasting && _castMuted) {
          unawaited(cast.mirrorLocalPlaying(playing));
        }
      }),
    );
    widget.state.castController.addListener(_onCastChanged);

    // Accessing localizations is not allowed before the first build, and
    // _open needs the current locale for its user-facing labels.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_open());
    });
    unawaited(_loadChapters());
  }

  String _preferredAudioLanguage() {
    final code = widget.state.localeCode;
    if (code != 'system' && code.isNotEmpty) return code;
    return WidgetsBinding.instance.platformDispatcher.locale.languageCode;
  }

  double _initialPlaybackRate() {
    for (final channel in widget.state.channels) {
      if (channel.id == widget.video.channelId) {
        return channel.defaultPlaybackRate ?? widget.state.playbackRate;
      }
    }
    return widget.state.playbackRate;
  }

  Future<void> _loadChapters() async {
    if (widget.video.isLocal) {
      if (mounted) setState(() => _chaptersLoaded = true);
      return;
    }
    if (widget.video.chapters.isNotEmpty) {
      if (mounted) {
        setState(() {
          _chapters = widget.video.chapters;
          _chaptersLoaded = true;
        });
      }
      return;
    }
    final chapters = await widget.state.fetchVideoChapters(widget.video);
    if (!mounted) return;
    setState(() {
      _chapters = chapters;
      _chaptersLoaded = true;
    });
  }

  Future<void> _showOutline() async {
    if (widget.video.isLocal) return;
    // Freeze the position when the user opens the outline, before any await
    // (chapter fetching), so a bookmark added from it points at this moment.
    final position = _playbackPosition;
    if (!_chaptersLoaded) await _loadChapters();
    if (!mounted) return;
    final target = await showDialog<Duration>(
      context: context,
      builder: (_) => VideoOutlineDialog(
        video: widget.video,
        chapters: _chapters,
        position: position,
        state: widget.state,
      ),
    );
    if (target != null && _ready) {
      await _player.seek(target);
      final cast = widget.state.castController;
      if (cast.isCasting && _castMuted) {
        unawaited(cast.seekTo(target));
      }
    }
  }

  Future<void> _addBookmark() async {
    if (widget.video.isLocal) return;
    // Capture the position before opening the dialog: the note must point at
    // the moment the button was clicked, not at the moment it is saved.
    final positionSeconds = _playbackPosition.inSeconds;
    final note = await showBookmarkNoteDialog(context);
    if (note == null || note.isEmpty) return;
    await widget.state.addBookmark(widget.video.id, positionSeconds, note);
    if (mounted) _toast(context.l10n.bookmarkSaved);
  }

  Future<void> _open({Duration? resumeAt}) async {
    if (_opening || !mounted) return;
    _opening = true;
    final l10n = context.l10n;
    try {
      Uri? mediaUri;
      String? quality;
      String? kind;
      String? localPathUsed;
      ResolvedStream? resolvedStream;
      Uri? externalAudioUri;
      String? externalAudioLanguage;

      final localPath = widget.video.localPath;
      if (localPath != null) {
        final localFile = File(localPath);
        if (await localFile.exists()) {
          mediaUri = Uri.file(localFile.path);
          quality = widget.video.isLocal
              ? l10n.localFileLabel
              : l10n.offlineLabel;
          kind = 'file';
          localPathUsed = localFile.path;
        }
      }

      if (mediaUri == null && widget.video.isLocal) {
        throw Exception(l10n.localFileNotFound(localPath ?? ''));
      }

      if (mediaUri == null) {
        final stream = await _resolveForOpen();
        resolvedStream = stream;
        mediaUri = await _playbackUri(stream);
        quality = stream.kind == 'audio'
            ? l10n.audioOnlyQuality
            : stream.quality;
        kind = stream.kind;
        externalAudioUri = await _proxiedAudioUri(stream);
        externalAudioLanguage = stream.audioLanguage;
      }

      if (!mounted) return;
      final headers = kind == 'hls'
          ? {'User-Agent': VisionOsHls.userAgent}
          : null;
      // Apply the resume point while the media loads instead of seeking after
      // playback starts. This avoids the initial jump and the extra delay.
      final startAt = _resumeStart(resumeAt);
      _lastPersistedSeconds = resumeAt == null
          ? (startAt?.inSeconds ?? -1)
          : -1;
      _uiPosition.value = startAt ?? Duration.zero;
      await _player.open(
        Media(
          mediaUri.toString(),
          start: startAt,
          extras: _mediaExtrasFor(externalAudioUri, externalAudioLanguage),
          httpHeaders: headers,
        ),
        play: true,
      );
      if (!mounted) return;
      // The media opened: only now does the resolved stream become page
      // state, so a failed open leaves the previous choices intact.
      if (resolvedStream != null) _adoptStreamChoices(resolvedStream);
      _quality = quality;
      _mediaUri = mediaUri;
      _streamKind = kind;
      _localPath = localPathUsed;
      _externalAudioUri = externalAudioUri;
      _externalAudioLanguage = externalAudioLanguage;
      _error = null;
      _errorDetails = null;
      await _player.setRate(_rate);
      if (!mounted) return;
      if (startAt != null) {
        unawaited(_persistProgress(startAt));
        _toast(l10n.resumedFrom(formatDuration(startAt.inSeconds)));
      }
      setState(() => _ready = true);
      // The analysis runs beside playback: the first seconds are audible at
      // the normal level, then the gain ramps up once the measurement is in.
      unawaited(_applyVolumeNormalization());
      _ensurePlaybackKeepAlive();
      if (widget.state.castController.isConnected) {
        // Mute immediately, before the cast-friendly stream is resolved, so
        // the local audio never overlaps the renderer.
        if (!_castMuted) _volumeBeforeCast = _player.state.volume;
        // Mark the mute before awaiting so a normalization ramp that is in
        // flight cannot restore the volume after this point.
        _castMuted = true;
        await _player.setVolume(0);
        if (!mounted) return;
        if (mounted) setState(() {});
      }
      if (!widget.video.isLocal) {
        await widget.state.markSeen(widget.video);
        if (!mounted) return;
      }
      if (widget.state.castController.isConnected) {
        await _startCasting();
        if (!mounted) return;
      }
      if (!widget.video.isLocal) {
        await _loadSponsorSegments();
      }
    } catch (e) {
      _showPlaybackError(e);
    } finally {
      _opening = false;
    }
  }

  Future<Media> _refreshMedia(Duration position, int attempt) async {
    final ResolvedStream stream;
    final resolve = widget.resolver;
    if (resolve != null) {
      stream = await resolve(widget.video.id);
    } else {
      stream = await _resolveWithCeiling();
    }
    if (!mounted) throw StateError('Player closed');
    _adoptStreamChoices(stream);
    final mediaUri = await _playbackUri(stream);
    final audioUri = await _proxiedAudioUri(stream);
    if (!mounted) throw StateError('Player closed');
    setState(() {
      _mediaUri = mediaUri;
      _streamKind = stream.kind;
      _quality = stream.kind == 'audio'
          ? context.l10n.audioOnlyQuality
          : stream.quality;
      _externalAudioUri = audioUri;
      _externalAudioLanguage = stream.audioLanguage;
      _error = null;
      _errorDetails = null;
    });
    return Media(
      mediaUri.toString(),
      start: position,
      extras: _mediaExtras(),
      httpHeaders: _httpHeadersFor(stream),
    );
  }

  /// googlevideo refuses ffmpeg's default agent, so HLS media is proxied and
  /// needs no header of its own.
  Map<String, String>? _httpHeadersFor(ResolvedStream stream) => null;

  /// Opens progressive streams through the loopback proxy.
  ///
  /// For some videos googlevideo rejects the request shapes a player uses
  /// (`HEAD`, no `Range`, open-ended `Range`) with 403, while it serves a
  /// bounded range. The proxy rewrites every request accordingly and refreshes
  /// the signed URL when its window is exhausted, so long playback and seeks
  /// continue without reopening the media. HLS keeps its own playlist handling
  /// and is opened directly.
  Future<Uri> _playbackUri(ResolvedStream stream) async {
    if (stream.kind == 'hls') {
      final server = _hlsServer ??= MediaServer(
        onLog: (message) {
          // Debug-only: field builds stay silent, and the HLS request log is
          // what makes a player that restarts or stalls diagnosable.
          assert(() {
            debugPrintSynchronously('HLS: $message');
            return true;
          }());
        },
        preferredAudioLanguage: _preferredAudioLanguage(),
      );
      return server.publishRemote(
        stream.url,
        contentType: 'application/vnd.apple.mpegurl',
        playlist: true,
        loopback: true,
        maxVariantBitrate: stream.hlsMaxBitrate,
        audioTrack: stream.activeAudioTrackKey ?? _selectedAudioTrackKey,
      );
    }
    if (stream.kind == 'file') {
      return stream.url;
    }
    return _streamProxy.publish(
      stream.url,
      contentType: mimeTypeForStreamKind(stream.kind),
      refresh: _freshVideoUrl,
      onExhausted: _onStreamExhausted,
    );
  }

  Future<Uri?> _proxiedAudioUri(ResolvedStream stream) async {
    final audio = stream.audioUrl;
    if (audio == null) return null;
    return _streamProxy.publish(
      audio,
      contentType: mimeTypeForStreamKind('audio'),
      refresh: _freshAudioUrl,
    );
  }

  /// Resolves the first open and every Retry with the explicit choices kept
  /// by the page. It deliberately keeps the first-open defaults (the resolver
  /// applies its own 360p cap and muxed preference) instead of going through
  /// the recovery path.
  Future<ResolvedStream> _resolveForOpen() {
    final resolve = widget.resolver;
    if (resolve != null) return resolve(widget.video.id);
    return _streamResolver.resolveVideo(
      widget.video.id,
      renditionHeight: _selectedRenditionHeight,
      audioTrackKey: _selectedAudioTrackKey,
    );
  }

  Future<ResolvedStream> _resolveStream() {
    final resolve = widget.resolver;
    if (resolve != null) return resolve(widget.video.id);
    return _resolveWithCeiling();
  }

  Future<ResolvedStream> _resolveWithCeiling() async {
    final ceiling = _qualityCeiling;
    final budget = _byteBudget;
    final stream = await _streamResolver.resolveVideo(
      widget.video.id,
      maxHeight: ceiling,
      preferMuxed:
          _selectedRenditionHeight == null && ceiling != null && ceiling <= 360,
      maxBytes: budget,
      renditionHeight: _selectedRenditionHeight,
      audioTrackKey: _selectedAudioTrackKey,
    );
    widget.onStreamResolved?.call(stream);
    return stream;
  }

  /// Keeps the lists and the active values in step with a resolved stream.
  ///
  /// A requested height or key the new master does not offer is replaced by
  /// the one that was honoured, so the buttons never claim a missing option.
  void _adoptStreamChoices(ResolvedStream stream) {
    _renditions = stream.renditions;
    _audioTracks = stream.audioTracks;
    _activeAudioTrackKey = stream.activeAudioTrackKey;
    final adopted = adoptStreamChoices(
      stream,
      selectedHeight: _selectedRenditionHeight,
      selectedAudioKey: _selectedAudioTrackKey,
    );
    _selectedRenditionHeight = adopted.renditionHeight;
    _selectedAudioTrackKey = adopted.audioTrackKey;
  }

  /// Reopens the current video with the selected rendition and audio track,
  /// at the same position and with the same pause state.
  Future<void> _switchStream() async {
    if (_switchingStream) return;
    final play = _player.isPlaybackIntended;
    final position = _playbackPosition;
    setState(() => _switchingStream = true);
    try {
      final stream = await _resolveStream();
      if (!mounted) return;
      final mediaUri = await _playbackUri(stream);
      final audioUri = await _proxiedAudioUri(stream);
      if (!mounted) return;
      final headers = stream.kind == 'hls'
          ? {'User-Agent': VisionOsHls.userAgent}
          : null;
      await _player.open(
        Media(
          mediaUri.toString(),
          start: position,
          extras: _mediaExtrasFor(audioUri, stream.audioLanguage),
          httpHeaders: headers,
        ),
        play: play,
      );
      if (!mounted) return;
      // The reopen succeeded: only now does the new stream become page state.
      // A failure before this point leaves the previous choices and media.
      _adoptStreamChoices(stream);
      final l10n = context.l10n;
      setState(() {
        _quality = stream.kind == 'audio'
            ? l10n.audioOnlyQuality
            : stream.quality;
        _mediaUri = mediaUri;
        _streamKind = stream.kind;
        _externalAudioUri = audioUri;
        _externalAudioLanguage = stream.audioLanguage;
        _error = null;
        _errorDetails = null;
        _uiPosition.value = position;
      });
      try {
        await _player.setRate(_rate);
      } on Object {
        // The media is open; a rate failure must not undo the switch.
      }
      if (!mounted) return;
      unawaited(_applyVolumeNormalization());
    } finally {
      if (mounted) setState(() => _switchingStream = false);
    }
  }

  Future<void> _chooseRendition(int? height) async {
    if (!_ready || _switchingStream) return;
    final previous = _selectedRenditionHeight;
    if (height == previous) return;
    setState(() => _selectedRenditionHeight = height);
    try {
      await _switchStream();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _selectedRenditionHeight = previous);
      _toast(_friendlyError(error, context.l10n));
    }
  }

  Future<void> _chooseAudioTrack(String key) async {
    if (!_ready || _switchingStream) return;
    final previous = _selectedAudioTrackKey;
    if (key == (previous ?? _activeAudioTrackKey)) return;
    setState(() => _selectedAudioTrackKey = key);
    try {
      await _switchStream();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _selectedAudioTrackKey = previous);
      _toast(_friendlyError(error, context.l10n));
    }
  }

  /// The two app-bar pickers, hidden for local files and while casting.
  List<Widget> _buildStreamButtons(CastController cast) {
    if (widget.video.isLocal || cast.isConnected) return const [];
    return [
      PlayerQualityButton(
        renditions: _renditions,
        selectedHeight: _selectedRenditionHeight,
        busy: _switchingStream,
        enabled: _ready,
        onSelected: (height) => unawaited(_chooseRendition(height)),
      ),
      PlayerAudioButton(
        tracks: _audioTracks,
        activeKey: _selectedAudioTrackKey ?? _activeAudioTrackKey,
        busy: _switchingStream,
        enabled: _ready,
        onSelected: (key) => unawaited(_chooseAudioTrack(key)),
      ),
    ];
  }

  /// A reopened stream landed somewhere else (usually at the end) because its
  /// URL cannot serve that offset: descend further and reopen again.
  void _onRenditionUnusable() {
    if (!mounted) return;
    final budget = _byteBudget;
    if (budget != null) {
      final halved = (budget / 2).round();
      _byteBudget = halved < _minBudgetBytes ? _minBudgetBytes : halved;
      _learnedBudget = _byteBudget;
    }
    final next = _nextLowerHeight(_qualityCeiling);
    if (next != null) _qualityCeiling = next;
    _stepDownSelectedRendition();
    debugPrintSynchronously(
      'StreamProxy: la rendition non serve questa posizione, '
      'scendo a ${_byteBudget ?? 0} byte / tetto ${_qualityCeiling ?? 'auto'}',
    );
    unawaited(_player.recoverNow());
  }

  /// Watches the proxy for the moment the origin refuses to serve more and
  /// continues with a rendition that fits. Polled instead of reported so a
  /// burst of player retries cannot hide the event.
  void _checkStreamBudget() {
    final served = _streamProxy.exhaustedAfter;
    if (served == null || !mounted) return;
    _onStreamExhausted(served);
  }

  /// Continues with the best rendition that fits the bytes the origin is
  /// willing to serve, reopening at the current position.
  ///
  /// Stepping down one rendition at a time reopened the media several times and
  /// could end at the smallest one: the measured allowance is the real limit,
  /// so the next rendition is chosen to fit inside it in a single hop.
  void _onStreamExhausted(int servedBytes) {
    if (!mounted || servedBytes <= 0) return;
    // Keep a margin: the next URL may serve a little less than this one.
    final budget = (servedBytes * 0.85).round();
    final previous = _byteBudget;
    if (previous != null && budget >= previous) return;
    _byteBudget = budget;
    _learnedBudget = budget;
    final next = _nextLowerHeight(_qualityCeiling);
    if (next != null) _qualityCeiling = next;
    _stepDownSelectedRendition();
    // Synchronous so the message is not dropped while the player retries.
    debugPrintSynchronously(
      'StreamProxy: budget ${budget ~/ 1024} KiB dopo $servedBytes byte, '
      'scelgo la rendition piu grande che ci sta',
    );
    unawaited(_player.recoverNow());
  }

  /// Makes an explicit rendition follow an automatic step-down, so the button
  /// never keeps claiming a height the player abandoned.
  void _stepDownSelectedRendition() {
    final selected = _selectedRenditionHeight;
    if (selected == null) return;
    _selectedRenditionHeight = nextLowerRenditionHeight(_renditions, selected);
  }

  static int? _nextLowerHeight(int? current) {
    const ladder = <int>[1080, 720, 480, 360, 144];
    // A desktop playback without a cap is already the best H.264 rendition,
    // so the first fallback skips straight past it.
    if (current == null) return 720;
    final index = ladder.indexOf(current);
    if (index < 0) return ladder.last;
    return index + 1 < ladder.length ? ladder[index + 1] : null;
  }

  Future<Uri?> _freshVideoUrl() async {
    if (!mounted) return null;
    try {
      return (await _resolveStream()).url;
    } on Object {
      return null;
    }
  }

  Future<Uri?> _freshAudioUrl() async {
    if (!mounted) return null;
    try {
      return (await _resolveStream()).audioUrl;
    } on Object {
      return null;
    }
  }

  Map<String, dynamic>? _mediaExtras() {
    return _mediaExtrasFor(_externalAudioUri, _externalAudioLanguage);
  }

  Map<String, dynamic>? _mediaExtrasFor(Uri? audio, String? language) {
    if (audio == null) return null;
    return {
      externalAudioUrlExtra: audio.toString(),
      externalAudioLanguageExtra: language,
    };
  }

  void _showPlaybackError(Object error) {
    if (!mounted) return;
    // Never leave audio playing behind the error stage. Recoverable stream
    // errors are handled by ResumablePlayer and never reach this method.
    _errorPause = _pauseAfterError();
    unawaited(PlaybackKeepAlive.end(_playbackKeepAliveToken));
    setState(() {
      _error = _friendlyError(error, context.l10n);
      _errorDetails = error.toString().replaceFirst('Exception: ', '');
    });
  }

  Future<void> _pauseAfterError() async {
    try {
      await _player.pause();
    } on Object {
      // The player may already be closing.
    }
  }

  void _onRecoveryChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadSponsorSegments() async {
    if (widget.video.isLocal) return;
    if (!widget.state.sponsorBlockEnabled) return;
    try {
      final segments = await widget.state.sponsorBlock.fetch(
        widget.video.id,
        widget.state.sponsorCategories,
      );
      if (!mounted) return;
      setState(() => _segments = segments);
    } catch (_) {
      // SponsorBlock is optional: a failure must never block playback.
    }
  }

  void _onPosition(Duration position) {
    if (!mounted || _player.isOpening || position != _player.position) return;
    _uiPosition.value = position;
    if (!widget.video.isLocal) {
      final now = DateTime.now();
      if (now.difference(_lastProgressSave).inSeconds >= 5) {
        unawaited(_persistProgress(position));
      }
    }
    final cast = widget.state.castController;
    final duration = _duration;
    if (duration != null &&
        duration.inMilliseconds > 0 &&
        position.inMilliseconds > duration.inMilliseconds * 0.9) {
      _markWatched();
    }

    for (final segment in _segments) {
      if (position.inMilliseconds >= segment.start.inMilliseconds &&
          position.inMilliseconds < segment.end.inMilliseconds) {
        if (_lastSkippedEndMs != segment.end.inMilliseconds) {
          _lastSkippedEndMs = segment.end.inMilliseconds;
          _player.seek(segment.end);
          if (cast.isCasting && _castMuted) {
            unawaited(cast.seekForwardTo(segment.end));
          }
          _toast(context.l10n.sponsorSkipped);
        }
        break;
      }
    }
  }

  /// Position to resume from: the explicit target (retry/restore), otherwise
  /// the last persisted second. Positions at the very end of a known duration
  /// are treated as completed and restart from the beginning.
  Duration? _resumeStart(Duration? resumeAt) {
    final total = widget.video.durationSeconds;
    bool atEnd(int seconds) =>
        total != null && total > 1 && seconds >= total - 1;
    if (resumeAt != null) {
      return resumeAt <= Duration.zero || atEnd(resumeAt.inSeconds)
          ? null
          : resumeAt;
    }
    if (widget.video.isLocal) return null;
    final saved = widget.state.progressFor(widget.video);
    if (saved <= 0 || atEnd(saved)) return null;
    return Duration(seconds: saved);
  }

  /// Latest known position, resilient to a player reset while backgrounded.
  Duration get _playbackPosition => _player.position;

  Future<void> _persistProgress([Duration? at]) async {
    if (widget.video.isLocal) return;
    final seconds = (at ?? _playbackPosition).inSeconds;
    if (seconds <= 0 || seconds == _lastPersistedSeconds) return;
    _lastPersistedSeconds = seconds;
    _lastProgressSave = DateTime.now();
    await widget.state.saveProgress(widget.video.id, seconds);
  }

  /// Keeps the process alive on Android while the app is in the background.
  ///
  /// The player is not paused here: the video keeps advancing, just like a
  /// music player. On Windows this is a no-op; on Android the foreground
  /// service (with its low-priority notification) stops the OS from killing
  /// the Flutter engine during playback. The service is deliberately started
  /// from the first lifecycle callback (`inactive`), while the activity is
  /// still visible, because Android 12+ restricts foreground-service starts
  /// from the background.
  void _onAppBackgrounded() {
    _appInBackground = true;
    unawaited(_persistProgress());
    _ensurePlaybackKeepAlive();
  }

  /// Starts the Android keep-alive when playback is expected to continue.
  ///
  /// Called on the first background lifecycle event and again after a
  /// successful reopen while the app is still hidden (for example a retry
  /// after a stream error).
  void _ensurePlaybackKeepAlive() {
    if (!_appInBackground) return;
    final playing =
        _player.isPlaybackIntended ||
        (!_ready && _opening) ||
        (widget.state.castController.isCasting && _castMuted);
    if (!playing) return;
    unawaited(
      PlaybackKeepAlive.begin(_playbackKeepAliveToken, widget.video.title),
    );
  }

  void _onAppResumed() {
    _appInBackground = false;
    _player.notifyAppResumed();
    unawaited(PlaybackKeepAlive.end(_playbackKeepAliveToken));
  }

  void _markWatched() {
    if (widget.video.isLocal) return;
    if (_watchedSent) return;
    _watchedSent = true;
    if (!_watched && mounted) {
      setState(() => _watched = true);
    }
    unawaited(widget.state.markWatched(widget.video));
  }

  void _toast(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: Duration(seconds: action == null ? 2 : 5),
        action: action,
      ),
    );
  }

  void _onCastChanged() {
    if (!mounted) return;
    final cast = widget.state.castController;
    if (cast.remotePlaying && _castMuted && _resumeLocalWhenRemoteStarts) {
      _resumeLocalWhenRemoteStarts = false;
      unawaited(_resumeLocalAtCastPosition(cast));
    }
    final failure = cast.error;
    final castError = failure == null
        ? null
        : castFailureText(context.l10n, failure);
    if (castError != null && castError != _lastCastError) {
      _lastCastError = castError;
      if (_castMuted) {
        // Keep local audio muted while the TV is connected. The user can
        // explicitly switch to local playback from the poster.
        _toast(
          castError,
          action: SnackBarAction(
            label: context.l10n.retry,
            onPressed: () => unawaited(_startCasting()),
          ),
        );
      }
    }
    if (!cast.isConnected && _castMuted) {
      unawaited(_restoreLocalAudio());
    }
    setState(() {});
  }

  /// Resumes the muted local player at the renderer's current position.
  ///
  /// The renderer starts while local playback is paused, so resuming from the
  /// original position would leave the local clock behind the TV for the rest
  /// of the video.
  Future<void> _resumeLocalAtCastPosition(CastController cast) async {
    final remote = await cast.getRemotePosition();
    if (!mounted || !_castMuted || !cast.remotePlaying) return;
    if (remote != null && remote > Duration.zero) {
      await _player.seek(remote);
      if (!mounted) return;
    }
    if (!_player.state.playing) {
      unawaited(_player.play());
    }
  }

  Future<void> _openCastDialog() async {
    final cast = widget.state.castController;
    final justConnected = await showCastDialog(context, cast);
    if (!mounted) return;
    if (justConnected == true &&
        cast.isConnected &&
        _ready &&
        _mediaUri != null) {
      await _startCasting();
    } else if (!cast.isConnected && _castMuted) {
      await _restoreLocalAudio();
    }
    if (mounted) setState(() {});
  }

  /// Sends the current video to the connected renderer.
  ///
  /// Local playback is paused (and muted) until the renderer confirms that it
  /// started; then both play from the same position. This avoids losing the
  /// first seconds on TVs with a slow handshake.
  Future<void> _startCasting() async {
    if (_castInFlight) return;
    _castInFlight = true;
    try {
      await _performCasting();
    } finally {
      _castInFlight = false;
    }
  }

  Future<void> _performCasting() async {
    final cast = widget.state.castController;
    final mediaUri = _mediaUri;
    if (!mounted || !cast.isConnected || mediaUri == null) return;

    final startAt = _playbackPosition;
    if (!_castMuted) _volumeBeforeCast = _player.state.volume;
    _castMuted = true;
    await _player.setVolume(0);
    if (!mounted) return;
    _resumeLocalWhenRemoteStarts = true;
    _castStartedAt = DateTime.now();
    _lastCastError = null;
    if (_player.state.playing) {
      await _player.pause();
      if (!mounted) return;
    }
    setState(() {});

    final ok = await cast.castVideo(
      video: widget.video,
      // A video-only fallback would play without audio on the renderer. Let
      // the cast resolver choose a muxed/HLS stream instead.
      fallbackUri: _streamKind == 'video' ? null : mediaUri,
      fallbackKind: _streamKind == 'video' ? null : _streamKind,
      localPath: _localPath,
      startAt: startAt,
    );
    if (!mounted) {
      unawaited(cast.stopPlayback(expectedVideoId: widget.video.id));
      return;
    }
    if (!ok) {
      if (!cast.isConnected) {
        await _restoreLocalAudio();
        return;
      }
      final failure = cast.error;
      final message = failure == null
          ? context.l10n.castSendFailed
          : castFailureText(context.l10n, failure);
      if (_lastCastError != message) {
        _lastCastError = message;
        _toast(
          message,
          action: SnackBarAction(
            label: context.l10n.retry,
            onPressed: () => unawaited(_startCasting()),
          ),
        );
      }
    }
    if (mounted) setState(() {});
  }

  /// Resumes playback on the renderer after the user pressed the poster's
  /// play button, or retries the whole handshake after an error.
  Future<void> _resumeCasting() async {
    final l10n = context.l10n;
    final cast = widget.state.castController;
    if (!mounted || !cast.isConnected) return;
    if (cast.playback == CastPlaybackState.error ||
        cast.currentVideo?.id != widget.video.id ||
        _mediaUri == null) {
      await _startCasting();
      return;
    }

    if (!_castMuted) _volumeBeforeCast = _player.state.volume;
    _castMuted = true;
    await _player.setVolume(0);
    if (!mounted) return;
    final startAt = _playbackPosition;
    _resumeLocalWhenRemoteStarts = true;
    _castStartedAt = DateTime.now();
    _lastCastError = null;
    if (_player.state.playing) {
      await _player.pause();
      if (!mounted) return;
    }
    // Align the device with the paused local position, then wait for the
    // renderer to confirm before resuming local playback.
    await cast.seekTo(startAt);
    final ok = await cast.play();
    if (!mounted) return;
    if (!ok) {
      final failure = cast.error;
      final message = failure == null
          ? l10n.castStartFailed
          : castFailureText(l10n, failure);
      if (!cast.isConnected) {
        await _restoreLocalAudio();
      }
      if (_lastCastError != message) {
        _lastCastError = message;
        _toast(
          message,
          action: SnackBarAction(
            label: l10n.retry,
            onPressed: () => unawaited(_startCasting()),
          ),
        );
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _restoreLocalAudio() async {
    if (!_castMuted) return;
    final resumeLocal = _resumeLocalWhenRemoteStarts;
    _resumeLocalWhenRemoteStarts = false;
    _castMuted = false;
    try {
      // A normalization gain can push the mixer above 100%; restore it as
      // measured instead of capping it back to the plain level.
      await _player.setVolume(
        _normalizationGainDb > 0
            ? AudioLoudnessCodec.volumePercentForGain(_normalizationGainDb)
            : _volumeBeforeCast.clamp(0, 200),
      );
      if (resumeLocal && !_player.state.playing) {
        unawaited(_player.play());
      }
    } on Object {
      // The player may be closing.
    }
    if (mounted) setState(() {});
  }

  Future<void> _allowFirewallAndRetry() async {
    final cast = widget.state.castController;
    final allowed = await cast.allowFirewall();
    if (!mounted) return;
    if (!allowed) {
      final failure = cast.error;
      final message = failure == null
          ? context.l10n.permissionNotGranted
          : castFailureText(context.l10n, failure);
      if (_lastCastError != message) {
        _lastCastError = message;
        _toast(message);
      }
      return;
    }
    await _startCasting();
  }

  Future<void> _useLocalOnly() async {
    await widget.state.castController.disconnect();
    await _restoreLocalAudio();
    if (mounted) _toast(context.l10n.castStopped);
  }

  /// Measures a quiet local file once, caches the result and raises the local
  /// mixer without opening a second audio device.
  ///
  /// Remote streams are intentionally excluded: YouTube already normalizes
  /// them, a muxed window would download video data again, and a second
  /// request for a signed split-audio URL can invalidate the one the player is
  /// using. Offline downloads are local files and use the same path.
  Future<void> _applyVolumeNormalization() async {
    if (!widget.state.normalizeVolume) return;
    final source = _normalizationSource();
    if (source == null) return;

    final epoch = ++_normalizationEpoch;
    final key = await _normalizationKey();
    if (!mounted || epoch != _normalizationEpoch) return;

    AudioLoudness? sample;
    try {
      sample = await widget.state.db.getAudioLoudness(key);
    } on Object {
      // A cache failure must not block playback; measure again below.
    }
    if (!mounted || epoch != _normalizationEpoch) return;

    if (sample == null) {
      sample = await _loudnessAnalyzer.analyze(source);
      if (!mounted || epoch != _normalizationEpoch || sample == null) return;
      try {
        await widget.state.db.saveAudioLoudness(key, sample);
      } on Object {
        // Losing the cache only costs a future re-analysis.
      }
    }

    if (!mounted ||
        epoch != _normalizationEpoch ||
        !widget.state.normalizeVolume) {
      return;
    }
    final gain = AudioLoudnessCodec.gainFor(sample);
    _normalizationGainDb = gain;
    if (gain <= 0 || _castMuted) return;
    await _rampAudioGain(gain);
  }

  Playable? _normalizationSource() {
    final localPath = _localPath;
    if (localPath == null) return null;
    return Media(Uri.file(localPath).toString());
  }

  Future<String> _normalizationKey() async {
    final localPath = _localPath!;
    try {
      final stat = await File(localPath).stat();
      return 'local:$localPath|${stat.size}|'
          '${stat.modified.millisecondsSinceEpoch}';
    } on Object {
      return 'local:$localPath';
    }
  }

  /// Moves the mixer in small steps so a measured gain never pops. The loop
  /// stops if the page closes or a cast starts and mutes the local player.
  Future<void> _rampAudioGain(double gainDb) async {
    final start = _player.state.volume;
    if (!start.isFinite || start <= 0) return;
    final target = AudioLoudnessCodec.volumePercentForGain(gainDb);
    const steps = 6;
    for (var step = 1; step <= steps; step++) {
      if (!mounted || _castMuted || !widget.state.normalizeVolume) return;
      final value = start + (target - start) * step / steps;
      try {
        await _player.setVolume(value);
      } on Object {
        return;
      }
      if (step < steps) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    }
  }

  Future<void> _retry() async {
    if (_opening || _retrying || !mounted) return;
    _retrying = true;
    _normalizationEpoch++;
    unawaited(_loudnessAnalyzer.cancel());
    try {
      final errorPause = _errorPause;
      _errorPause = null;
      if (errorPause != null) await errorPause;
      if (!mounted) return;
      final resumeAt = _playbackPosition;
      final cast = widget.state.castController;
      if (cast.isCasting && cast.currentVideo?.id == widget.video.id) {
        await cast.stopPlayback(expectedVideoId: widget.video.id);
        if (!mounted) return;
      }
      setState(() {
        _error = null;
        _errorDetails = null;
        _ready = false;
        _lastSkippedEndMs = null;
        _mediaUri = null;
        _streamKind = null;
        _localPath = null;
        _externalAudioUri = null;
        _externalAudioLanguage = null;
      });
      await _player.stop();
      if (!mounted) return;
      await _open(resumeAt: resumeAt);
    } finally {
      _retrying = false;
    }
  }

  Future<void> _openExternal() async {
    if (widget.video.isLocal) return;
    await launchUrl(
      Uri.parse(widget.video.url),
      mode: LaunchMode.externalApplication,
    );
  }

  @override
  void didChangeMetrics() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _onAppResumed();
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        // `inactive` arrives first on both Android and Windows. Starting the
        // keep-alive on the first callback leaves the activity visible, which
        // is what Android requires for a foreground service.
        _onAppBackgrounded();
      case AppLifecycleState.detached:
        unawaited(_persistProgress());
        unawaited(PlaybackKeepAlive.end(_playbackKeepAliveToken));
    }
  }

  @override
  void dispose() {
    _streamResolver.close();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    unawaited(_persistProgress());
    _uiPosition.dispose();
    _uiDuration.dispose();
    final cast = widget.state.castController;
    cast.removeListener(_onCastChanged);
    if (cast.currentVideo?.id == widget.video.id) {
      unawaited(cast.stopPlayback(expectedVideoId: widget.video.id));
    }
    HardwareKeyboard.instance.removeHandler(_handleGlobalKey);
    _player.recovery.removeListener(_onRecoveryChanged);
    _seekAccumulator.dispose();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    _budgetTimer?.cancel();
    _budgetTimer = null;
    _normalizationEpoch++;
    unawaited(PlaybackKeepAlive.end(_playbackKeepAliveToken));
    unawaited(_loudnessAnalyzer.dispose());
    unawaited(_player.dispose());
    unawaited(_streamProxy.close());
    unawaited(_hlsServer?.close() ?? Future<void>.value());
    super.dispose();
  }

  bool _handleGlobalKey(KeyEvent event) {
    if (!mounted || !_ready || _speedMenuOpen) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.keyJ) {
      _seekBy(-10);
      return true;
    }
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.keyL) {
      _seekBy(10);
      return true;
    }
    return false;
  }

  void _seekBy(int seconds) {
    if (!_ready) return;
    _seekAccumulator.add(
      Duration(seconds: seconds),
      base: _playbackPosition,
      max: _duration,
    );
    setState(() {});
  }

  void _setRate(double value) {
    final rate = value.clamp(0.25, 3.5).toDouble();
    setState(() => _rate = rate);
    if (_ready) unawaited(_player.setRate(rate));

    Channel? channel;
    for (final item in widget.state.channels) {
      if (item.id == widget.video.channelId) {
        channel = item;
        break;
      }
    }
    if (channel?.defaultPlaybackRate != null) {
      unawaited(widget.state.setChannelPlaybackRate(channel!.id, rate));
    } else {
      unawaited(widget.state.setPlaybackRate(rate));
    }
  }

  Widget _buildStage(CastController cast) {
    if (_error != null) {
      return _PlayerError(
        message: _error!,
        details: _errorDetails,
        local: widget.video.isLocal,
        onRetry: _retry,
        onOpenExternal: _openExternal,
      );
    }
    final recoveryStatus = _player.recovery.value;
    if (!_ready) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(strokeWidth: 2),
            const SizedBox(height: 14),
            Text(
              recoveryStatus.isReconnecting
                  ? context.l10n.streamReconnecting(
                      recoveryStatus.attempt,
                      recoveryStatus.maxAttempts,
                    )
                  : widget.video.isLocal
                  ? context.l10n.openingFile
                  : context.l10n.resolvingStream,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: ExpeditusColors.muted,
                fontSize: 12,
              ),
            ),
          ],
        ),
      );
    }
    final showCastCover =
        _castMuted && cast.isConnected && cast.isCasting && !cast.remotePlaying;
    return Stack(
      fit: StackFit.expand,
      children: [
        MaterialVideoControlsTheme(
          normal: const MaterialVideoControlsThemeData(
            seekBarPositionColor: ExpeditusColors.accent,
            seekBarThumbColor: ExpeditusColors.accent,
            seekBarBufferColor: ExpeditusColors.border,
            seekBarColor: ExpeditusColors.border,
            seekBarHeight: 3,
          ),
          fullscreen: const MaterialVideoControlsThemeData(
            seekBarPositionColor: ExpeditusColors.accent,
            seekBarThumbColor: ExpeditusColors.accent,
            seekBarBufferColor: ExpeditusColors.border,
            seekBarColor: ExpeditusColors.border,
            seekBarHeight: 3,
          ),
          child: Video(
            key: ValueKey('player-video-$_videoEpoch'),
            controller: _controller,
            controls: MaterialVideoControls,
            fit: BoxFit.contain,
            // PlayerPage owns the exact pause/resume position; media_kit's
            // generic background pause would leave stale clock state.
            pauseUponEnteringBackgroundMode: false,
            resumeUponEnteringForegroundMode: false,
            onExitFullscreen: () async {
              // MediaKit hides the system UI and locks landscape while the
              // fullscreen route is open. Restore both, then recreate the
              // texture so the surface returns to the in-page stage.
              await SystemChrome.setEnabledSystemUIMode(
                SystemUiMode.edgeToEdge,
              );
              await SystemChrome.setPreferredOrientations(
                DeviceOrientation.values,
              );
              await Future<void>.delayed(const Duration(milliseconds: 250));
              if (mounted) setState(() => _videoEpoch++);
            },
          ),
        ),
        if (showCastCover)
          Positioned.fill(
            child: CastWaitingCover(
              cache: widget.state.coverCache,
              video: widget.video,
              deviceName:
                  cast.connectedDeviceName ?? context.l10n.deviceFallback,
              starting: cast.playback == CastPlaybackState.starting,
              firewallRequired: cast.firewallRequired,
              firewallBusy: cast.firewallBusy,
              onPlay: _resumeCasting,
              onAllowFirewall: _allowFirewallAndRetry,
              onUseLocal: _useLocalOnly,
            ),
          ),
        if (recoveryStatus.isReconnecting)
          _StreamRecoveryBanner(
            attempt: recoveryStatus.attempt,
            maxAttempts: recoveryStatus.maxAttempts,
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cast = widget.state.castController;
    final size = MediaQuery.sizeOf(context);
    final compact = size.width < 860 || size.height < 480;
    final veryShort = size.height < 480;
    return Scaffold(
      key: const Key('player-page'),
      backgroundColor: Colors.black,
      appBar: _buildAppBar(cast, compact),
      body: Column(
        children: [
          Expanded(child: _buildStage(cast)),
          if (!veryShort)
            SafeArea(
              top: false,
              child: AnimatedBuilder(
                animation: _footerListenable,
                builder: (context, _) => _PlayerFooter(
                  video: widget.video,
                  watched: _watched,
                  queued: _queued,
                  compact: compact,
                  quality: _quality,
                  castStatus: cast.isConnected
                      ? _castMuted
                            ? context.l10n.castFooterMuted(
                                cast.connectedDeviceName ??
                                    context.l10n.deviceFallback,
                              )
                            : context.l10n.castFooter(
                                cast.connectedDeviceName ??
                                    context.l10n.deviceFallback,
                              )
                      : null,
                  position: _uiPosition.value,
                  duration: _uiDuration.value,
                  sponsorSegments: _segments.length,
                  sponsorEnabled: widget.state.sponsorBlockEnabled,
                  onOpenExternal: _openExternal,
                  onToggleWatched: _toggleWatched,
                  onToggleQueued: _toggleQueued,
                  onSeekBack: () => _seekBy(-10),
                  onSeekForward: () => _seekBy(10),
                  onSeek: _seekTo,
                ),
              ),
            ),
        ],
      ),
    );
  }

  PreferredSizeWidget _buildAppBar(CastController cast, bool compact) {
    final local = widget.video.isLocal;
    return AppBar(
      backgroundColor: Colors.black,
      foregroundColor: ExpeditusColors.text,
      elevation: 0,
      scrolledUnderElevation: 0,
      title: Text(
        widget.video.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
      actions: compact
          ? [
              ..._buildStreamButtons(cast),
              PopupMenuButton<_PlayerAction>(
                key: const Key('player-menu'),
                tooltip: context.l10n.videoActions,
                onSelected: _onPlayerAction,
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: _PlayerAction.speed,
                    child: _menuRow(
                      Icons.speed_rounded,
                      context.l10n.playerSpeedMenu(
                        '${_rate.toStringAsFixed(2)}×',
                      ),
                    ),
                  ),
                  if (!local)
                    PopupMenuItem(
                      value: _PlayerAction.chapters,
                      child: _menuRow(
                        Icons.format_list_bulleted_rounded,
                        context.l10n.chaptersAndBookmarks,
                      ),
                    ),
                  if (!local)
                    PopupMenuItem(
                      value: _PlayerAction.bookmark,
                      child: _menuRow(
                        Icons.bookmark_add_outlined,
                        context.l10n.addBookmark,
                      ),
                    ),
                  if (supportsDlnaCast)
                    PopupMenuItem(
                      value: _PlayerAction.cast,
                      child: _menuRow(
                        Icons.cast_rounded,
                        cast.isConnected
                            ? context.l10n.castedTo(
                                cast.connectedDeviceName ??
                                    context.l10n.deviceFallback,
                              )
                            : context.l10n.castToDevice,
                      ),
                    ),
                  if (!local)
                    PopupMenuItem(
                      value: _PlayerAction.watched,
                      child: _menuRow(
                        _watched
                            ? Icons.check_circle_rounded
                            : Icons.check_circle_outline_rounded,
                        _watched
                            ? context.l10n.markUnwatched
                            : context.l10n.markWatched,
                      ),
                    ),
                  if (!local)
                    PopupMenuItem(
                      value: _PlayerAction.queued,
                      child: _menuRow(
                        _queued
                            ? Icons.watch_later_rounded
                            : Icons.watch_later_outlined,
                        _queued
                            ? context.l10n.removeFromWatchLater
                            : context.l10n.navWatchLater,
                      ),
                    ),
                  if (!local)
                    PopupMenuItem(
                      value: _PlayerAction.external,
                      child: _menuRow(
                        Icons.open_in_new_rounded,
                        context.l10n.openOnYouTube,
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 4),
            ]
          : [
              if (supportsDlnaCast)
                IconButton(
                  key: const Key('cast-button'),
                  tooltip: cast.isConnected
                      ? context.l10n.castedTo(
                          cast.connectedDeviceName ??
                              context.l10n.deviceFallback,
                        )
                      : context.l10n.castToDevice,
                  onPressed: _openCastDialog,
                  icon: Icon(
                    cast.isConnected
                        ? Icons.cast_connected_rounded
                        : Icons.cast_rounded,
                    color: cast.isConnected ? ExpeditusColors.accent : null,
                  ),
                ),
              if (!local) ...[
                IconButton(
                  key: const Key('chapters-button'),
                  tooltip: context.l10n.chaptersAndBookmarks,
                  onPressed: _showOutline,
                  icon: const Icon(Icons.format_list_bulleted_rounded),
                ),
                IconButton(
                  key: const Key('bookmark-add-button'),
                  tooltip: context.l10n.addBookmark,
                  onPressed: _addBookmark,
                  icon: const Icon(Icons.bookmark_add_outlined),
                ),
              ],
              ..._buildStreamButtons(cast),
              PopupMenuButton<double>(
                key: const Key('speed-button'),
                tooltip: context.l10n.playbackSpeed,
                initialValue: _rate,
                onOpened: () => _speedMenuOpen = true,
                onCanceled: () => _speedMenuOpen = false,
                onSelected: (rate) {
                  _speedMenuOpen = false;
                  _setRate(rate);
                },
                constraints: const BoxConstraints(maxHeight: 360),
                itemBuilder: (context) => [
                  for (final rate in playbackRates)
                    PopupMenuItem<double>(
                      value: rate,
                      child: Text('${rate.toStringAsFixed(2)}×'),
                    ),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.speed_rounded, size: 17),
                      const SizedBox(width: 4),
                      Text(
                        '${_rate.toStringAsFixed(2)}×',
                        style: const TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ),
              if (!local) ...[
                IconButton(
                  tooltip: _watched
                      ? context.l10n.markUnwatched
                      : context.l10n.markWatched,
                  onPressed: _toggleWatched,
                  icon: Icon(
                    _watched
                        ? Icons.check_circle_rounded
                        : Icons.check_circle_outline_rounded,
                    color: _watched
                        ? ExpeditusColors.green
                        : ExpeditusColors.muted,
                  ),
                ),
                IconButton(
                  tooltip: _queued
                      ? context.l10n.removeFromWatchLater
                      : context.l10n.navWatchLater,
                  onPressed: _toggleQueued,
                  icon: Icon(
                    _queued
                        ? Icons.watch_later_rounded
                        : Icons.watch_later_outlined,
                    color: _queued
                        ? ExpeditusColors.accent
                        : ExpeditusColors.muted,
                  ),
                ),
                IconButton(
                  tooltip: context.l10n.openOnYouTubeWithKey,
                  onPressed: _openExternal,
                  icon: const Icon(Icons.open_in_new_rounded),
                ),
              ],
              const SizedBox(width: 8),
            ],
    );
  }

  static Widget _menuRow(IconData icon, String label) {
    return Row(
      children: [
        Icon(icon, size: 20),
        const SizedBox(width: 12),
        Flexible(child: Text(label)),
      ],
    );
  }

  void _onPlayerAction(_PlayerAction action) {
    switch (action) {
      case _PlayerAction.speed:
        unawaited(_showSpeedSheet());
      case _PlayerAction.chapters:
        unawaited(_showOutline());
      case _PlayerAction.bookmark:
        unawaited(_addBookmark());
      case _PlayerAction.cast:
        unawaited(_openCastDialog());
      case _PlayerAction.watched:
        _toggleWatched();
      case _PlayerAction.queued:
        _toggleQueued();
      case _PlayerAction.external:
        unawaited(_openExternal());
    }
  }

  Future<void> _showSpeedSheet() async {
    final selected = await showModalBottomSheet<double>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.65,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(
                  context.l10n.playbackSpeed,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              for (final rate in playbackRates)
                ListTile(
                  title: Text('${rate.toStringAsFixed(2)}×'),
                  trailing: rate == _rate
                      ? const Icon(
                          Icons.check_rounded,
                          color: ExpeditusColors.accent,
                        )
                      : null,
                  onTap: () => Navigator.of(context).pop(rate),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected != null && mounted) _setRate(selected);
  }

  void _toggleWatched() {
    setState(() => _watched = !_watched);
    unawaited(widget.state.toggleWatched(widget.video));
    _toast(
      _watched ? context.l10n.markedWatched : context.l10n.markedUnwatched,
    );
  }

  void _toggleQueued() {
    setState(() => _queued = !_queued);
    unawaited(widget.state.toggleQueued(widget.video));
    _toast(
      _queued
          ? context.l10n.addedToWatchLater
          : context.l10n.removedFromWatchLater,
    );
  }

  void _seekTo(Duration target) {
    if (!_ready) return;
    final total = _duration;
    final clamped = total == null
        ? target
        : Duration(
            milliseconds: target.inMilliseconds.clamp(0, total.inMilliseconds),
          );
    _uiPosition.value = clamped;
    unawaited(_player.seek(clamped));
    final cast = widget.state.castController;
    if (cast.isCasting && _castMuted) {
      unawaited(cast.seekTo(clamped));
    }
  }

  static String _friendlyError(Object error, AppLocalizations l10n) {
    final text = error.toString().replaceFirst('Exception: ', '');
    final lower = text.toLowerCase();
    if (lower.contains('sign in') || lower.contains('bot')) {
      return l10n.youtubeVerificationRequired;
    }
    if (lower.contains('unavailable') ||
        lower.contains('private') ||
        lower.contains('removed') ||
        lower.contains('does not exist')) {
      return l10n.videoUnavailable;
    }
    if (lower.contains('no muxed stream') ||
        lower.contains('no playable stream')) {
      return l10n.noDownloadableFormat;
    }
    if (lower.contains('stall') ||
        lower.contains('non è ripartita') ||
        lower.contains('not resumed')) {
      return l10n.streamStalled;
    }
    if (lower.contains('network') ||
        lower.contains('connection') ||
        lower.contains('offline') ||
        lower.contains('timeout') ||
        lower.contains('timed out') ||
        lower.contains('socket') ||
        lower.contains('dns') ||
        lower.contains('http')) {
      return l10n.networkUnstable;
    }
    return l10n.playbackFailed;
  }
}

class _StreamRecoveryBanner extends StatelessWidget {
  const _StreamRecoveryBanner({
    required this.attempt,
    required this.maxAttempts,
  });

  final int attempt;
  final int maxAttempts;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 16,
      left: 16,
      right: 16,
      child: IgnorePointer(
        child: SafeArea(
          bottom: false,
          child: Center(
            child: Material(
              color: ExpeditusColors.surface.withValues(alpha: 0.94),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 9,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        context.l10n.streamReconnecting(attempt, maxAttempts),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: ExpeditusColors.text,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayerError extends StatelessWidget {
  const _PlayerError({
    required this.message,
    required this.local,
    required this.onRetry,
    required this.onOpenExternal,
    this.details,
  });

  final String message;
  final String? details;
  final bool local;
  final VoidCallback onRetry;
  final VoidCallback onOpenExternal;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 460,
              minHeight: constraints.maxHeight > 48
                  ? constraints.maxHeight - 48
                  : 0,
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.error_outline_rounded,
                  size: 40,
                  color: ExpeditusColors.red,
                ),
                const SizedBox(height: 12),
                Text(
                  local
                      ? l10n.playerErrorFileTitle
                      : l10n.playerErrorStreamTitle,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  message,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: ExpeditusColors.muted,
                    fontSize: 12.5,
                    height: 1.45,
                  ),
                ),
                if (details != null && details!.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Theme(
                    data: Theme.of(context)
                        .copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: EdgeInsets.zero,
                      title: Text(
                        l10n.technicalDetails,
                        style: const TextStyle(
                          color: ExpeditusColors.muted,
                          fontSize: 11.5,
                        ),
                      ),
                      children: [
                        SelectableText(
                          details!,
                          style: const TextStyle(
                            color: ExpeditusColors.muted,
                            fontSize: 10.5,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(l10n.retry),
                    ),
                    if (!local) ...[
                      const SizedBox(width: 10),
                      FilledButton.icon(
                        onPressed: onOpenExternal,
                        icon: const Icon(Icons.open_in_new_rounded, size: 18),
                        label: Text(l10n.openOnYouTube),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayerFooter extends StatefulWidget {
  const _PlayerFooter({
    required this.video,
    required this.watched,
    required this.queued,
    required this.compact,
    required this.quality,
    required this.castStatus,
    required this.position,
    required this.duration,
    required this.sponsorSegments,
    required this.sponsorEnabled,
    required this.onOpenExternal,
    required this.onToggleWatched,
    required this.onToggleQueued,
    required this.onSeekBack,
    required this.onSeekForward,
    required this.onSeek,
  });

  final VideoItem video;
  final bool watched;
  final bool queued;
  final bool compact;
  final String? quality;
  final String? castStatus;
  final Duration position;
  final Duration? duration;
  final int sponsorSegments;
  final bool sponsorEnabled;
  final VoidCallback onOpenExternal;
  final VoidCallback onToggleWatched;
  final VoidCallback onToggleQueued;
  final VoidCallback onSeekBack;
  final VoidCallback onSeekForward;
  final ValueChanged<Duration> onSeek;

  @override
  State<_PlayerFooter> createState() => _PlayerFooterState();
}

class _PlayerFooterState extends State<_PlayerFooter> {
  double? _dragFraction;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final video = widget.video;
    final duration = widget.duration;
    final displayedPosition = _dragFraction != null && duration != null
        ? Duration(
            milliseconds: (duration.inMilliseconds * _dragFraction!).round(),
          )
        : widget.position;
    final progress = duration != null && duration.inMilliseconds > 0
        ? (displayedPosition.inMilliseconds / duration.inMilliseconds).clamp(
            0.0,
            1.0,
          )
        : 0.0;
    final currentLabel = displayedPosition.inSeconds <= 0
        ? '0:00'
        : formatDuration(displayedPosition.inSeconds);
    final totalLabel = duration == null || duration.inSeconds <= 0
        ? '--:--'
        : formatDuration(duration.inSeconds);
    final timeLabel = '$currentLabel / $totalLabel';
    final description = video.description.trim();

    return Container(
      width: double.infinity,
      color: ExpeditusColors.surface,
      padding: EdgeInsets.fromLTRB(
        widget.compact ? 16 : 24,
        widget.compact ? 10 : 14,
        widget.compact ? 16 : 24,
        widget.compact ? 8 : 16,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  (video.isLocal ? l10n.localVideoLabel : video.channelTitle)
                      .toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: ExpeditusColors.accent,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.1,
                  ),
                ),
              ),
              const Spacer(),
              if (widget.castStatus != null)
                Flexible(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.cast_connected_rounded,
                        size: 12,
                        color: ExpeditusColors.accent,
                      ),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          widget.castStatus!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: ExpeditusColors.accent,
                            fontSize: 10.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else if (widget.quality != null)
                Text(
                  video.isLocal
                      ? l10n.localFileMp4
                      : video.isDownloaded
                      ? l10n.offlineMp4
                      : l10n.directStreamQuality(widget.quality ?? ''),
                  style: const TextStyle(
                    color: ExpeditusColors.muted,
                    fontSize: 10.5,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            video.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w600,
              height: 1.25,
            ),
          ),
          if (description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              description,
              maxLines: widget.compact ? 2 : 3,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: ExpeditusColors.muted,
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (widget.compact)
            _buildCompactControls(timeLabel, progress, duration)
          else
            _buildDesktopControls(timeLabel, progress),
        ],
      ),
    );
  }

  Widget _buildCompactControls(
    String timeLabel,
    double progress,
    Duration? duration,
  ) {
    final l10n = context.l10n;
    return Column(
      children: [
        Row(
          children: [
            Text(
              timeLabel,
              style: const TextStyle(
                color: ExpeditusColors.muted,
                fontSize: 10.5,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        SizedBox(
          height: 34,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 16),
            ),
            child: Slider(
              value: progress,
              onChanged: duration == null
                  ? null
                  : (value) => setState(() => _dragFraction = value),
              onChangeStart: duration == null
                  ? null
                  : (value) => setState(() => _dragFraction = value),
              onChangeEnd: duration == null
                  ? null
                  : (value) {
                      setState(() => _dragFraction = null);
                      widget.onSeek(
                        Duration(
                          milliseconds: (duration.inMilliseconds * value)
                              .round(),
                        ),
                      );
                    },
            ),
          ),
        ),
        Row(
          children: [
            IconButton(
              key: const Key('seek-back-button'),
              tooltip: l10n.seekBack10,
              onPressed: widget.onSeekBack,
              icon: const Icon(Icons.replay_10_rounded, size: 21),
            ),
            IconButton(
              key: const Key('seek-forward-button'),
              tooltip: l10n.seekForward10,
              onPressed: widget.onSeekForward,
              icon: const Icon(Icons.forward_10_rounded, size: 21),
            ),
            const Spacer(),
            if (!widget.video.isLocal && widget.sponsorEnabled)
              Flexible(
                child: Text(
                  widget.sponsorSegments > 0
                      ? l10n.sponsorBlockCount(widget.sponsorSegments)
                      : l10n.sponsorBlockActive,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    color: widget.sponsorSegments > 0
                        ? ExpeditusColors.green
                        : ExpeditusColors.muted,
                    fontSize: 10.5,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildDesktopControls(String timeLabel, double progress) {
    final l10n = context.l10n;
    final video = widget.video;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          flex: 3,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 2,
              backgroundColor: ExpeditusColors.border,
              color: ExpeditusColors.accent,
            ),
          ),
        ),
        Expanded(
          flex: 2,
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                timeLabel,
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: ExpeditusColors.muted,
                  fontSize: 10.5,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          flex: 1,
          child: IconButton(
            key: const Key('seek-back-button'),
            tooltip: l10n.seekBack10Key,
            onPressed: widget.onSeekBack,
            icon: const Icon(Icons.replay_10_rounded, size: 20),
          ),
        ),
        Expanded(
          flex: 1,
          child: IconButton(
            key: const Key('seek-forward-button'),
            tooltip: l10n.seekForward10Key,
            onPressed: widget.onSeekForward,
            icon: const Icon(Icons.forward_10_rounded, size: 20),
          ),
        ),
        if (!video.isLocal)
          Expanded(
            flex: 2,
            child: Align(
              alignment: Alignment.centerLeft,
              child: widget.sponsorEnabled
                  ? Text(
                      widget.sponsorSegments > 0
                          ? l10n.sponsorBlockSegments(widget.sponsorSegments)
                          : l10n.sponsorBlockActive,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: widget.sponsorSegments > 0
                            ? ExpeditusColors.green
                            : ExpeditusColors.muted,
                        fontSize: 10.5,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        if (!video.isLocal) ...[
          Expanded(
            flex: 1,
            child: IconButton(
              tooltip: widget.watched ? l10n.markUnwatched : l10n.markWatched,
              onPressed: widget.onToggleWatched,
              icon: Icon(
                widget.watched
                    ? Icons.check_circle_rounded
                    : Icons.check_circle_outline_rounded,
                color: widget.watched
                    ? ExpeditusColors.green
                    : ExpeditusColors.muted,
                size: 18,
              ),
            ),
          ),
          Expanded(
            flex: 1,
            child: IconButton(
              tooltip: widget.queued
                  ? l10n.removeFromWatchLater
                  : l10n.navWatchLater,
              onPressed: widget.onToggleQueued,
              icon: Icon(
                widget.queued
                    ? Icons.watch_later_rounded
                    : Icons.watch_later_outlined,
                color: widget.queued
                    ? ExpeditusColors.accent
                    : ExpeditusColors.muted,
                size: 18,
              ),
            ),
          ),
          Expanded(
            flex: 1,
            child: IconButton(
              tooltip: l10n.openOnYouTube,
              onPressed: widget.onOpenExternal,
              icon: const Icon(Icons.open_in_new_rounded, size: 17),
            ),
          ),
        ],
      ],
    );
  }
}

enum _PlayerAction {
  speed,
  chapters,
  bookmark,
  cast,
  watched,
  queued,
  external,
}
