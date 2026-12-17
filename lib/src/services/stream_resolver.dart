import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'visionos_hls.dart';
import 'youtube_http_client.dart';

/// Extras keys used by the player to attach a separate audio stream to a
/// video-only rendition.
const externalAudioUrlExtra = 'expeditus.externalAudioUrl';
const externalAudioLanguageExtra = 'expeditus.externalAudioLanguage';

/// A selectable video rendition: one height, the highest bitrate offered at
/// it.
class StreamRendition {
  const StreamRendition({required this.height, required this.bitrate});

  final int height;
  final int bitrate;
}

/// A selectable audio rendition of the current stream.
class StreamAudioTrack {
  const StreamAudioTrack({
    required this.key,
    required this.label,
    this.language,
    this.original = false,
  });

  /// Stable identity the player sends back to the resolver and the server:
  /// the language when present, otherwise the display name.
  final String key;
  final String label;
  final String? language;
  final bool original;

  /// Short code for a compact button, e.g. `IT` for `it-IT`.
  String get shortLabel {
    final code = language?.trim().toLowerCase().replaceAll('_', '-');
    final primary = code == null || code.isEmpty ? null : code.split('-').first;
    return primary == null || primary.isEmpty ? label : primary.toUpperCase();
  }
}

class ResolvedStream {
  const ResolvedStream({
    required this.url,
    required this.quality,
    required this.kind,
    this.audioUrl,
    this.audioLanguage,
    this.hlsMaxBitrate,
    this.renditions = const [],
    this.audioTracks = const [],
    this.activeRenditionHeight,
    this.activeAudioTrackKey,
  });

  final Uri url;
  final String quality;
  final String kind;

  /// Separate audio URL for a video-only rendition. YouTube sometimes offers
  /// no muxed/HLS stream for a video, but still exposes video-only and
  /// audio-only tracks separately.
  final Uri? audioUrl;
  final String? audioLanguage;

  /// Highest HLS variant bandwidth the connection can sustain, measured when
  /// the manifest was resolved. The local media server publishes that
  /// rendition (and the one below it), so the player neither starts at the top
  /// quality nor downloads every rendition playlist.
  final int? hlsMaxBitrate;

  /// Selectable video renditions, ascending by height. Empty when the stream
  /// offers no choice (local files, muxed progressive streams).
  final List<StreamRendition> renditions;

  /// Selectable audio renditions. Empty when the stream carries a single
  /// muxed audio track.
  final List<StreamAudioTrack> audioTracks;

  /// Height actually chosen, including the automatic pick.
  final int? activeRenditionHeight;

  /// Audio rendition actually chosen by the selection rules.
  final String? activeAudioTrackKey;

  String get mimeType => mimeTypeForStreamKind(kind);
}

YoutubeApiClient localizeYoutubeClient(
  YoutubeApiClient client,
  String? languageCode,
) {
  final code = languageCode?.trim().toLowerCase();
  if (code == null || code.isEmpty || code == 'en') return client;
  final payload =
      jsonDecode(jsonEncode(client.payload)) as Map<String, dynamic>;
  final context = payload['context'] as Map<String, dynamic>;
  final node = context['client'] as Map<String, dynamic>;
  node['hl'] = code;
  node['gl'] = switch (code) {
    'it' => 'IT',
    'de' => 'DE',
    'es' => 'ES',
    'fr' => 'FR',
    'pt' => 'PT',
    'ja' => 'JP',
    'ko' => 'KR',
    _ => 'US',
  };
  return YoutubeApiClient(payload, client.apiUrl, headers: client.headers);
}

String mimeTypeForStreamKind(String kind) {
  switch (kind) {
    case 'hls':
      return 'application/vnd.apple.mpegurl';
    case 'audio':
      return 'audio/mp4';
    default:
      return 'video/mp4';
  }
}

/// One extraction attempt. Closing it aborts its HTTP requests, including the
/// extractor's internal retries, rather than only abandoning a timed-out Future.
abstract class StreamManifestRequest {
  Future<StreamManifest> load(
    String videoId,
    YoutubeApiClient client, {
    required bool requireWatchPage,
  });

  void close();
}

class _YoutubeManifestRequest implements StreamManifestRequest {
  // googlevideo rejects HEAD for some videos and the extractor treats that as a
  // dead manifest, so stream probing must not send HEAD. See
  // RangedHeadHttpClient.
  final _youtube = YoutubeExplode(httpClient: RangedHeadHttpClient());

  @override
  Future<StreamManifest> load(
    String videoId,
    YoutubeApiClient client, {
    required bool requireWatchPage,
  }) => _youtube.videos.streamsClient.getManifest(
    videoId,
    ytClients: [client],
    requireWatchPage: requireWatchPage,
  );

  @override
  void close() => _youtube.close();
}

class StreamResolver {
  StreamResolver({
    StreamManifestRequest Function()? requestFactory,
    bool? android,
    this.languageCode,
    this.requestTimeout = const Duration(seconds: 12),
    this.hlsPreferenceWindow = const Duration(milliseconds: 750),
    this.visionOs,
  }) : _requestFactory = requestFactory ?? _YoutubeManifestRequest.new,
       _android = android ?? Platform.isAndroid;

  final StreamManifestRequest Function() _requestFactory;
  final bool _android;

  /// Preferred YouTube language/region. It makes YouTube mark the original
  /// audio track as default instead of the English auto-dub.
  final String? languageCode;

  /// Resolves the video through the visionOS client, which offers an HLS
  /// manifest that is not throttled. See [VisionOsHls]. Null disables the
  /// route, which keeps tests off the network.
  final VisionOsHls? visionOs;

  final Duration requestTimeout;
  final Duration hlsPreferenceWindow;
  final Map<StreamManifestRequest, Completer<StreamManifest>> _active = {};
  bool _closed = false;

  static Future<ResolvedStream> resolve(String videoId) async {
    final resolver = StreamResolver();
    try {
      return await resolver.resolveVideo(videoId);
    } finally {
      resolver.close();
    }
  }

  Future<ResolvedStream> resolveVideo(
    String videoId, {
    int? maxHeight,
    bool preferMuxed = false,
    int? maxBytes,
    int? renditionHeight,
    String? audioTrackKey,
  }) async {
    // The default cap is the same on every platform: a desktop LAN can
    // sustain a 4K VP9 rendition, but the decoder then cannot keep up and the
    // picture stays black while the audio plays. A caller that wants a higher
    // ceiling passes one explicitly.
    maxHeight ??= 360;
    if (_closed) throw StateError('Stream resolver closed');
    // HLS first: its segments are small separate requests, so the origin keeps
    // serving them while a progressive signed URL is refused after a few MiB.
    // The attempt is skipped entirely, without yielding, when this resolver has
    // no visionOS client, so the synchronous start of the other paths (and the
    // cancel-on-close behaviour) is unchanged.
    if (visionOs != null) {
      final hls = await _tryHls(
        videoId,
        maxHeight: maxHeight,
        renditionHeight: renditionHeight,
        audioTrackKey: audioTrackKey,
      );
      if (hls != null) return hls;
    }
    if (_android && !preferMuxed) {
      final fast = await _resolveAndroidFast(
        videoId,
        maxHeight: maxHeight,
        maxBytes: maxBytes,
        renditionHeight: renditionHeight,
        audioTrackKey: audioTrackKey,
      );
      if (fast != null) return fast;
    }
    // getManifest with several clients waits for ALL of them. Return as soon
    // as one client supplies usable media, and use the others only as fallback.
    final attempts = [
      if (!_android) (YoutubeApiClient.ios, false),
      (YoutubeApiClient.ios, true),
      (YoutubeApiClient.androidSdkless, true),
    ];
    Object? lastError;
    for (final (client, requireWatchPage) in attempts) {
      if (_closed) throw StateError('Stream resolver closed');
      try {
        return await _attempt(
          videoId,
          client,
          requireWatchPage: requireWatchPage,
          maxHeight: maxHeight,
          preferMuxed: preferMuxed,
          maxBytes: maxBytes,
          renditionHeight: renditionHeight,
          audioTrackKey: audioTrackKey,
        );
      } catch (error) {
        if (_closed) rethrow;
        lastError = error;
      }
    }
    throw lastError ?? Exception('No playable stream for this video.');
  }

  Future<ResolvedStream?> _tryHls(
    String videoId, {
    int? maxHeight,
    int? renditionHeight,
    String? audioTrackKey,
  }) async {
    final visionOs = this.visionOs!;
    try {
      final stream = await visionOs.resolve(
        videoId,
        languageCode: languageCode,
        maxHeight: maxHeight,
        renditionHeight: renditionHeight,
        audioTrackKey: audioTrackKey,
      );
      if (stream == null) return null;
      return stream;
    } on Object {
      // Any failure here is a reason to fall back to the progressive path.
      return null;
    }
  }

  Future<ResolvedStream?> _resolveAndroidFast(
    String videoId, {
    int? maxHeight,
    int? maxBytes,
    int? renditionHeight,
    String? audioTrackKey,
  }) async {
    final pending = <StreamManifestRequest>{};
    Future<ResolvedStream?> attempt(YoutubeApiClient client) async {
      try {
        return await _attempt(
          videoId,
          client,
          requireWatchPage: false,
          maxHeight: maxHeight,
          maxBytes: maxBytes,
          renditionHeight: renditionHeight,
          audioTrackKey: audioTrackKey,
          pending: pending,
        );
      } catch (_) {
        return null;
      }
    }

    final ios = attempt(YoutubeApiClient.ios);
    final android = attempt(YoutubeApiClient.androidSdkless);
    try {
      final first = await Future.any([ios, android]);
      if (_closed) throw StateError('Stream resolver closed');
      if (first == null || first.kind == 'audio') {
        final candidates = (await Future.wait([ios, android])).nonNulls
            .toList();
        if (_closed) throw StateError('Stream resolver closed');
        for (final kind in ['hls', 'muxed', 'audio']) {
          for (final stream in candidates) {
            if (stream.kind == kind) return stream;
          }
        }
        return null;
      }
      if (first.kind == 'hls') return first;
      // Android often returns MP4 quickly while iOS retries failing requests.
      // Give a nearby HLS result a short preference window, then cancel the
      // slower extraction instead of making a usable stream wait for it.
      final preferred = await ios.timeout(
        hlsPreferenceWindow,
        onTimeout: () => null,
      );
      if (_closed) throw StateError('Stream resolver closed');
      return preferred?.kind == 'hls' ? preferred : first;
    } finally {
      for (final request in pending.toList()) {
        final result = _active.remove(request);
        if (result == null) continue;
        if (!result.isCompleted) {
          result.completeError(StateError('Stream attempt cancelled'));
        }
        request.close();
      }
    }
  }

  Future<ResolvedStream> _attempt(
    String videoId,
    YoutubeApiClient client, {
    required bool requireWatchPage,
    int? maxHeight,
    bool preferMuxed = false,
    int? maxBytes,
    int? renditionHeight,
    String? audioTrackKey,
    Set<StreamManifestRequest>? pending,
  }) async {
    if (_closed) throw StateError('Stream resolver closed');
    final request = _requestFactory();
    final localizedClient = localizeYoutubeClient(client, languageCode);
    final result = Completer<StreamManifest>();
    _active[request] = result;
    pending?.add(request);
    try {
      request
          .load(videoId, localizedClient, requireWatchPage: requireWatchPage)
          .then(
            (manifest) {
              if (!result.isCompleted) result.complete(manifest);
            },
            onError: (Object error, StackTrace stack) {
              if (!result.isCompleted) result.completeError(error, stack);
            },
          );
      final manifest = await result.future.timeout(requestTimeout);
      return selectStream(
        manifest,
        maxHeight: maxHeight,
        preferMuxed: preferMuxed,
        preferredLanguage: languageCode,
        maxBytes: maxBytes,
        renditionHeight: renditionHeight,
        audioTrackKey: audioTrackKey,
      );
    } finally {
      pending?.remove(request);
      if (_active.remove(request) != null) request.close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    visionOs?.close();
    for (final entry in _active.entries) {
      if (!entry.value.isCompleted) {
        entry.value.completeError(StateError('Stream resolver closed'));
      }
      entry.key.close();
    }
    _active.clear();
  }

  static ResolvedStream selectStream(
    StreamManifest manifest, {
    int? maxHeight,
    bool preferMuxed = false,
    String? preferredLanguage,
    int? maxBytes,
    int? renditionHeight,
    String? audioTrackKey,
  }) {
    // An explicit rendition replaces the ceiling: the user may ask for a
    // height above the automatic 360p cap. A height the manifest does not
    // offer resolves to the closest lower one (else the lowest), so the choice
    // matches a menu entry and the button can follow it.
    final renditions = _renditionsFor(manifest);
    final targetHeight = _targetHeight(renditions, renditionHeight);
    final effectiveMaxHeight = targetHeight ?? maxHeight;
    // A signed URL only serves the first part of a file here, so a rendition
    // larger than what the origin served can never finish. When a budget is
    // known, prefer the largest rendition that fits inside it.
    if (maxBytes != null) {
      final fitting = _largestFitting(
        manifest,
        maxBytes,
        effectiveMaxHeight,
        preferredLanguage: preferredLanguage,
        trackKey: audioTrackKey,
      );
      if (fitting != null) {
        return ResolvedStream(
          url: fitting.url,
          quality: '${fitting.quality} · entro budget',
          kind: fitting.kind,
          audioUrl: fitting.audioUrl,
          audioLanguage: fitting.audioLanguage,
          renditions: renditions,
          audioTracks: fitting.audioTracks,
          activeRenditionHeight: fitting.height,
          activeAudioTrackKey: fitting.activeAudioTrackKey,
        );
      }
    }
    if (preferMuxed && manifest.muxed.isNotEmpty) {
      final stream = targetHeight == null
          ? manifest.muxed.withHighestBitrate()
          : _atHeight(manifest.muxed, targetHeight);
      if (stream != null) {
        return ResolvedStream(
          url: stream.url,
          quality: '${stream.qualityLabel} · muxed',
          kind: 'muxed',
          renditions: renditions,
          activeRenditionHeight: stream.videoResolution.height,
        );
      }
    }

    // An explicit height must reach the rendition the menu showed, even when
    // it is a video-only one above a smaller muxed: the muxed and HLS-muxed
    // branches below would otherwise keep the smaller picture.
    if (targetHeight != null) {
      final hlsAtTarget = _atHeight(
        manifest.hls.whereType<HlsMuxedStreamInfo>(),
        targetHeight,
      );
      if (hlsAtTarget != null) {
        return ResolvedStream(
          url: hlsAtTarget.url,
          quality: '${hlsAtTarget.qualityLabel} · HLS',
          kind: 'hls',
          renditions: renditions,
          activeRenditionHeight: targetHeight,
        );
      }
      final muxedAtTarget = _atHeight(manifest.muxed, targetHeight);
      if (muxedAtTarget != null) {
        return ResolvedStream(
          url: muxedAtTarget.url,
          quality: '${muxedAtTarget.qualityLabel} · muxed',
          kind: 'muxed',
          renditions: renditions,
          activeRenditionHeight: targetHeight,
        );
      }
      final split = _selectSplitStream(
        manifest,
        maxHeight: targetHeight,
        preferredLanguage: preferredLanguage,
        trackKey: audioTrackKey,
        renditions: renditions,
      );
      if (split != null) return split;
    }

    final hlsMuxed = manifest.hls.whereType<HlsMuxedStreamInfo>().toList();
    if (hlsMuxed.isNotEmpty) {
      final eligible = effectiveMaxHeight == null
          ? hlsMuxed
          : hlsMuxed
                .where((s) => s.videoResolution.height <= effectiveMaxHeight)
                .toList();
      eligible.sort((a, b) {
        final resolution = b.videoResolution.height.compareTo(
          a.videoResolution.height,
        );
        return resolution != 0 ? resolution : b.bitrate.compareTo(a.bitrate);
      });
      // If no rendition fits the mobile budget, use the smallest one.
      final stream = eligible.isNotEmpty
          ? eligible.first
          : (hlsMuxed..sort(
                  (a, b) => a.videoResolution.height.compareTo(
                    b.videoResolution.height,
                  ),
                ))
                .first;
      return ResolvedStream(
        url: stream.url,
        quality: '${stream.qualityLabel} · HLS',
        kind: 'hls',
        renditions: renditions,
        activeRenditionHeight: stream.videoResolution.height,
      );
    }

    if (manifest.muxed.isNotEmpty) {
      final eligible = targetHeight == null
          ? manifest.muxed
          : manifest.muxed
                .where((s) => s.videoResolution.height <= targetHeight)
                .toList();
      final pool = eligible.isNotEmpty ? eligible : manifest.muxed;
      final stream = pool.withHighestBitrate();
      return ResolvedStream(
        url: stream.url,
        quality: '${stream.qualityLabel} · muxed',
        kind: 'muxed',
        renditions: renditions,
        activeRenditionHeight: stream.videoResolution.height,
      );
    }

    final fallback = _selectSplitStream(
      manifest,
      maxHeight: effectiveMaxHeight,
      preferredLanguage: preferredLanguage,
      trackKey: audioTrackKey,
      renditions: renditions,
    );
    if (fallback != null) return fallback;

    if (manifest.audioOnly.isNotEmpty) {
      final stream = _selectAudio(
        manifest.audioOnly,
        preferredLanguage: preferredLanguage,
        trackKey: audioTrackKey,
      );
      return ResolvedStream(
        url: stream.url,
        quality: 'audio',
        kind: 'audio',
        audioTracks: _audioTracksFor(manifest.audioOnly),
        activeAudioTrackKey: _audioKey(stream),
      );
    }

    throw Exception('No playable stream for this video.');
  }

  static ResolvedStream? _selectSplitStream(
    StreamManifest manifest, {
    required int? maxHeight,
    required String? preferredLanguage,
    required String? trackKey,
    required List<StreamRendition> renditions,
  }) {
    if (manifest.videoOnly.isEmpty || manifest.audioOnly.isEmpty) return null;

    final video = _selectVideo(manifest.videoOnly, maxHeight: maxHeight);
    final audio = _selectAudio(
      manifest.audioOnly,
      preferredLanguage: preferredLanguage,
      trackKey: trackKey,
    );
    final language = audio.audioTrack?.id.split('.').first;
    return ResolvedStream(
      url: video.url,
      quality: '${video.qualityLabel} · video+audio',
      kind: 'video',
      audioUrl: audio.url,
      audioLanguage: language,
      renditions: renditions,
      audioTracks: _audioTracksFor(manifest.audioOnly),
      activeRenditionHeight: video.videoResolution.height,
      activeAudioTrackKey: _audioKey(audio),
    );
  }

  /// One menu entry per height, H.264 when the manifest offers any codec at
  /// that height, highest bitrate at it.
  static List<StreamRendition> _renditionsFor(StreamManifest manifest) {
    final video = <VideoStreamInfo>[
      ...manifest.hls.whereType<HlsMuxedStreamInfo>(),
      ...manifest.muxed,
      ...manifest.videoOnly,
    ];
    final byHeight = <int, List<VideoStreamInfo>>{};
    for (final stream in video) {
      final height = stream.videoResolution.height;
      if (height <= 0) continue;
      byHeight.putIfAbsent(height, () => []).add(stream);
    }
    final heights = byHeight.keys.toList()..sort();
    return [
      for (final height in heights)
        StreamRendition(
          height: height,
          bitrate: _heaviestAtHeight(byHeight[height]!).bitrate.bitsPerSecond,
        ),
    ];
  }

  static VideoStreamInfo _heaviestAtHeight(List<VideoStreamInfo> streams) {
    final avc = streams
        .where((stream) => _videoCodecRank(stream) == 3)
        .toList();
    final pool = avc.isNotEmpty ? avc : streams;
    return pool.reduce(
      (a, b) => b.bitrate.bitsPerSecond > a.bitrate.bitsPerSecond ? b : a,
    );
  }

  /// Audio menu entries, one per key: the same language can appear more than
  /// once at different bitrates.
  static List<StreamAudioTrack> _audioTracksFor(
    List<AudioOnlyStreamInfo> streams,
  ) {
    final seen = <String>{};
    final tracks = <StreamAudioTrack>[];
    for (final stream in streams) {
      final key = _audioKey(stream);
      if (key.isEmpty || !seen.add(key)) continue;
      tracks.add(
        StreamAudioTrack(
          key: key,
          label: stream.audioTrack?.displayName ?? key,
          language: key,
          original: (stream.audioTrack?.displayName ?? '')
              .toLowerCase()
              .contains('original'),
        ),
      );
    }
    return tracks;
  }

  /// Stable audio identity: the language prefix of the track id.
  static String _audioKey(AudioOnlyStreamInfo stream) {
    final id = (stream.audioTrack?.id ?? '').trim();
    if (id.isNotEmpty) return id.split('.').first;
    return (stream.audioTrack?.displayName ?? '').trim();
  }

  /// The menu entry an explicit request resolves to: the exact height when
  /// offered, otherwise the closest lower, otherwise the lowest.
  static int? _targetHeight(List<StreamRendition> renditions, int? requested) {
    if (requested == null) return null;
    if (renditions.isEmpty) return requested;
    final heights = renditions.map((rendition) => rendition.height).toList()
      ..sort();
    if (heights.contains(requested)) return requested;
    final below = heights.where((height) => height < requested);
    return below.isNotEmpty ? below.last : heights.first;
  }

  /// The heaviest stream exactly at [height], or null.
  static T? _atHeight<T extends VideoStreamInfo>(
    Iterable<T> streams,
    int height,
  ) {
    T? best;
    for (final stream in streams) {
      if (stream.videoResolution.height != height) continue;
      if (best == null ||
          stream.bitrate.bitsPerSecond > best.bitrate.bitsPerSecond) {
        best = stream;
      }
    }
    return best;
  }

  static VideoOnlyStreamInfo _selectVideo(
    List<VideoOnlyStreamInfo> streams, {
    required int? maxHeight,
  }) {
    final eligible = maxHeight == null
        ? streams.toList()
        : streams
              .where((stream) => stream.videoResolution.height <= maxHeight)
              .toList();
    final fits = eligible.isNotEmpty;
    final candidates = fits ? eligible : streams.toList();
    candidates.sort((a, b) {
      final resolution = b.videoResolution.height.compareTo(
        a.videoResolution.height,
      );
      if (resolution != 0) return fits ? resolution : -resolution;
      final codec = _videoCodecRank(b).compareTo(_videoCodecRank(a));
      if (codec != 0) return codec;
      return b.bitrate.compareTo(a.bitrate);
    });
    return candidates.first;
  }

  static int _videoCodecRank(VideoStreamInfo stream) {
    final codec = stream.videoCodec.toLowerCase();
    if (codec.startsWith('avc1') || codec.contains('h264')) return 3;
    if (codec.startsWith('vp9') || codec.contains('vp09')) return 2;
    if (codec.startsWith('av01')) return 1;
    return 0;
  }

  static AudioOnlyStreamInfo _selectAudio(
    List<AudioOnlyStreamInfo> streams, {
    required String? preferredLanguage,
    String? trackKey,
  }) {
    final preferred = preferredLanguage?.toLowerCase();
    final wanted = trackKey?.trim().toLowerCase();
    int score(AudioOnlyStreamInfo stream) {
      final track = stream.audioTrack;
      final name = (track?.displayName ?? '').toLowerCase();
      final id = (track?.id ?? '').toLowerCase();
      var value = 0;
      if (wanted != null &&
          wanted.isNotEmpty &&
          (id == wanted ||
              id.startsWith('$wanted.') ||
              id.startsWith('$wanted-') ||
              name == wanted)) {
        value += 1000;
      }
      if (name.contains('original')) value += 100;
      if (track?.audioIsDefault == true) value += 50;
      if (preferred != null &&
          preferred.isNotEmpty &&
          (id == preferred ||
              id.startsWith('$preferred.') ||
              id.startsWith('$preferred-'))) {
        value += 40;
      }
      if (stream.audioCodec.startsWith('mp4a')) value += 10;
      return value;
    }

    final sorted = streams.toList()
      ..sort((a, b) {
        final byScore = score(b).compareTo(score(a));
        if (byScore != 0) return byScore;
        return b.bitrate.compareTo(a.bitrate);
      });
    return sorted.first;
  }

  /// Largest rendition whose media fits in [maxBytes], preferring muxed (one
  /// file, no external audio) and then the highest resolution that fits.
  static _BudgetChoice? _largestFitting(
    StreamManifest manifest,
    int maxBytes,
    int? maxHeight, {
    required String? preferredLanguage,
    String? trackKey,
  }) {
    bool heightOk(int height) => maxHeight == null || height <= maxHeight;
    final muxed =
        manifest.muxed
            .where(
              (s) =>
                  s.size.totalBytes <= maxBytes &&
                  heightOk(s.videoResolution.height),
            )
            .toList()
          ..sort((a, b) => b.size.totalBytes.compareTo(a.size.totalBytes));
    if (muxed.isNotEmpty) {
      final s = muxed.first;
      return _BudgetChoice(
        url: s.url,
        quality: s.qualityLabel,
        kind: 'muxed',
        height: s.videoResolution.height,
      );
    }
    final video =
        manifest.videoOnly
            .where(
              (s) =>
                  s.size.totalBytes <= maxBytes &&
                  heightOk(s.videoResolution.height),
            )
            .toList()
          ..sort((a, b) => b.size.totalBytes.compareTo(a.size.totalBytes));
    if (video.isEmpty) return null;
    final audio = manifest.audioOnly.isEmpty
        ? null
        : _selectAudio(
            manifest.audioOnly,
            preferredLanguage: preferredLanguage,
            trackKey: trackKey,
          );
    final chosen = video.first;
    return _BudgetChoice(
      url: chosen.url,
      quality: chosen.qualityLabel,
      kind: 'video',
      audioUrl: audio?.url,
      audioLanguage: audio?.audioTrack?.id.split('.').first,
      height: chosen.videoResolution.height,
      audioTracks: audio == null
          ? const []
          : _audioTracksFor(manifest.audioOnly),
      activeAudioTrackKey: audio == null ? null : _audioKey(audio),
    );
  }

  /// Resolves a stream for a DLNA renderer.
  ///
  /// A progressive muxed MP4 is the safest format for a TV: many renderers do
  /// not support YouTube's HLS variant. HLS is kept as a fallback and is
  /// proxied through the app's local media server.
  static Future<ResolvedStream> resolveForCasting(String videoId) async {
    final youtube = YoutubeExplode(httpClient: RangedHeadHttpClient());
    try {
      final manifest = await youtube.videos.streamsClient.getManifest(
        videoId,
        ytClients: [YoutubeApiClient.ios, YoutubeApiClient.androidSdkless],
      );

      if (manifest.muxed.isNotEmpty) {
        final stream = manifest.muxed.withHighestBitrate();
        return ResolvedStream(
          url: stream.url,
          quality: '${stream.qualityLabel} · muxed',
          kind: 'muxed',
        );
      }

      final hlsMuxed = manifest.hls.whereType<HlsMuxedStreamInfo>().toList();
      if (hlsMuxed.isNotEmpty) {
        final stream = hlsMuxed.withHighestBitrate();
        return ResolvedStream(
          url: stream.url,
          quality: '${stream.qualityLabel} · HLS',
          kind: 'hls',
        );
      }

      if (manifest.audioOnly.isNotEmpty) {
        final stream = manifest.audioOnly.withHighestBitrate();
        return ResolvedStream(url: stream.url, quality: 'audio', kind: 'audio');
      }

      throw Exception('No playable stream for this video.');
    } finally {
      youtube.close();
    }
  }
}

class _BudgetChoice {
  const _BudgetChoice({
    required this.url,
    required this.quality,
    required this.kind,
    this.audioUrl,
    this.audioLanguage,
    this.height,
    this.audioTracks = const [],
    this.activeAudioTrackKey,
  });

  final Uri url;
  final String quality;
  final String kind;
  final Uri? audioUrl;
  final String? audioLanguage;
  final int? height;
  final List<StreamAudioTrack> audioTracks;
  final String? activeAudioTrackKey;
}
