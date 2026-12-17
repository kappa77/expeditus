import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'hls_audio.dart';
import 'stream_resolver.dart';

/// Remembers how fast the network measured a moment ago.
///
/// A page is recreated for every video, and a recovery resolves the stream
/// again, so the sample must outlive one [VisionOsHls] instance: retrying the
/// probe on every open would delay the very startup it is meant to shorten.
class NetworkSpeedCache {
  NetworkSpeedCache({this.ttl = const Duration(minutes: 10)});

  final Duration ttl;
  int? _bitsPerSecond;
  DateTime? _measuredAt;

  int? fresh(DateTime now) {
    final bitsPerSecond = _bitsPerSecond;
    final measuredAt = _measuredAt;
    if (bitsPerSecond == null || measuredAt == null) return null;
    if (now.difference(measuredAt) >= ttl) return null;
    return bitsPerSecond;
  }

  void store(int bitsPerSecond, DateTime now) {
    _bitsPerSecond = bitsPerSecond;
    _measuredAt = now;
  }

  void reset() {
    _bitsPerSecond = null;
    _measuredAt = null;
  }
}

/// Resolves a video through YouTube's visionOS client, which returns an HLS
/// manifest with an unthrottled playlists.
///
/// The extractors commonly used for progressive streams are refused by
/// googlevideo after the first few megabytes of a signed URL (measured 5-15
/// MiB, per client, independent of pacing), so long videos cannot be played to
/// the end that way. The visionOS player answers with a DVR HLS manifest whose
/// segments are separate small requests: reading all of them for a 15 minute
/// video served 329 MiB without a single refusal.
///
/// The manifest URL is handed to the player, which reads the variant, the audio
/// group and every segment itself. A player left alone starts with the highest
/// variant it finds, so this class measures what the network actually delivers
/// and reports the variant that fits: the player is then served a master
/// playlist reduced to that one, which also avoids probing every rendition.
class VisionOsHls {
  VisionOsHls({
    http.Client? client,
    this.timeout = const Duration(seconds: 15),
    DateTime Function()? clock,
    NetworkSpeedCache? speedCache,
    this.fallbackLanguageCode = defaultLanguageCode,
  }) : _client = client ?? http.Client(),
       _clock = clock ?? DateTime.now,
       _speedCache = speedCache ?? sharedSpeedCache;

  final http.Client _client;
  final Duration timeout;
  final DateTime Function() _clock;
  final NetworkSpeedCache _speedCache;
  bool _closed = false;

  /// Language used when the caller does not name one.
  ///
  /// It mirrors the application's own default locale: English is not a neutral
  /// choice here, because YouTube answers an English client with the English
  /// auto-dub and English metadata.
  static const defaultLanguageCode = 'it';

  final String fallbackLanguageCode;

  /// One measurement is shared by every page for a while: opening another
  /// video, or recovering the current one, must not probe the network again.
  static final NetworkSpeedCache sharedSpeedCache = NetworkSpeedCache();

  /// Share of the measured throughput a rendition may use. The rest covers TCP
  /// overhead, a momentary dip and the bitrate peaks a segment can carry over
  /// its declared average.
  static const _bandwidthMargin = 0.6;

  /// Used when the network cannot be measured. Starting a 1080p rendition on a
  /// guess is what made videos take minutes to start on a phone.
  static const fallbackBitsPerSecond = 1000000;

  /// Smallest budget worth asking for; below this no variant fits anyway.
  static const _minBitsPerSecond = 250000;

  /// User agent the media requests must carry. googlevideo refuses ffmpeg's
  /// own agent, so the player is given this one with the HLS manifest.
  static const userAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  static const _consentCookie =
      'SOCS=CAISFAgDEgoxMDQxNTY0MDg4GgJlbiABGgYIgMD32AY';

  /// Returns the HLS manifest for [videoId], or null when this client cannot
  /// offer one (age gates, premieres, unavailable videos).
  ///
  /// [maxHeight] caps the rendition height; the bandwidth measurement decides
  /// which rendition below that cap fits the connection. An explicit
  /// [renditionHeight] skips the measurement and may exceed [maxHeight],
  /// because the user asked for it. [audioTrackKey] wins over [languageCode]
  /// when the audio rendition is chosen.
  Future<ResolvedStream?> resolve(
    String videoId, {
    String? languageCode,
    int? maxHeight,
    int? renditionHeight,
    String? audioTrackKey,
  }) async {
    if (_closed) throw StateError('VisionOsHls is closed');
    final language = _language(languageCode);
    final config = await _pageConfig(videoId, language);
    if (config == null) return null;
    final payload = await _player(videoId, config, language: language);
    if (payload == null) return null;
    final streaming = payload['streamingData'];
    if (streaming is! Map) return null;
    final hls = streaming['hlsManifestUrl'];
    if (hls is! String || hls.isEmpty) return null;
    final uri = Uri.tryParse(hls);
    if (uri == null || uri.host.isEmpty) return null;
    final variant = await _selectVariant(
      uri,
      language: language,
      maxHeight: maxHeight,
      renditionHeight: renditionHeight,
      audioTrackKey: audioTrackKey,
    );
    return ResolvedStream(
      url: uri,
      quality: variant.quality,
      kind: 'hls',
      hlsMaxBitrate: variant.bitsPerSecond,
      renditions: variant.renditions,
      audioTracks: variant.audioTracks,
      activeRenditionHeight: variant.activeRenditionHeight,
      activeAudioTrackKey: variant.activeAudioTrackKey,
    );
  }

  /// Reads the master playlist, measures the network on its lightest variant
  /// and returns the heaviest one the connection can sustain under [maxHeight].
  ///
  /// Any failure falls back to a conservative cap instead of the top variant:
  /// a slow start is better than a playback that never begins.
  Future<_Selection> _selectVariant(
    Uri masterUri, {
    required String language,
    int? maxHeight,
    int? renditionHeight,
    String? audioTrackKey,
  }) async {
    try {
      final master = await _client
          .get(masterUri, headers: _headers(language))
          .timeout(timeout);
      if (master.statusCode != 200) return const _Selection.unmeasured();
      final lines = const LineSplitter().convert(
        utf8.decode(master.bodyBytes, allowMalformed: true),
      );
      final variants = _parseVariants(lines, masterUri);
      if (variants.isEmpty) return const _Selection.notMaster();
      final renditions = _renditions(variants);
      final audioRenditions = parseHlsAudio(lines);
      final hasSelectableAvc = variants.any(
        (variant) => variant.codecRank == _codecRankAvc1,
      );

      final _Variant chosen;
      if (renditionHeight != null && hasSelectableAvc) {
        // The user picked a height: no probe, no ceiling.
        chosen = _chooseAtHeight(variants, renditionHeight);
      } else {
        final allowed = maxHeight == null
            ? variants
            : variants
                  .where(
                    (variant) =>
                        variant.height <= 0 || variant.height <= maxHeight,
                  )
                  .toList();
        final candidates = allowed.isEmpty ? variants : allowed;
        final bitsPerSecond = await _measure(
          candidates,
          master.bodyBytes.length,
          language,
        );
        final budget = ((bitsPerSecond * _bandwidthMargin).round()).clamp(
          _minBitsPerSecond,
          1 << 40,
        );
        final fitting = candidates
            .where((variant) => variant.bandwidth <= budget)
            .toList();
        chosen = _choose(fitting.isNotEmpty ? fitting : candidates);
      }

      final audio = chooseHlsAudio(
        audioRenditions,
        variantGroup: chosen.audioGroup,
        trackKey: audioTrackKey,
        language: language,
      );
      final activeAudioKey = audio?.key;

      return _Selection(
        bitsPerSecond: chosen.bandwidth,
        quality: chosen.height > 0 ? '${chosen.height}p · HLS' : 'HLS',
        renditions: renditions,
        audioTracks: _audioTracks(audioRenditions),
        activeRenditionHeight: chosen.height > 0 ? chosen.height : null,
        activeAudioTrackKey: activeAudioKey == null || activeAudioKey.isEmpty
            ? null
            : activeAudioKey,
      );
    } on Object {
      // The master may be unavailable or unreadable; the player can still try
      // it. Cap it anyway so it does not start at the top.
      return const _Selection.unmeasured();
    }
  }

  /// One menu entry per height, H.264 only: VP9/AV1 over HLS are fragmented
  /// MP4 with an `EXT-X-MAP` init segment that the local segment server does
  /// not serve reliably, so they are never selectable. A master with no H.264
  /// has no selectable rendition; the automatic path still falls back to the
  /// variants it has.
  static List<StreamRendition> _renditions(List<_Variant> variants) {
    final byHeight = <int, int>{};
    for (final variant in variants) {
      if (variant.codecRank != _codecRankAvc1) continue;
      if (variant.height <= 0) continue;
      final previous = byHeight[variant.height];
      if (previous == null || variant.bandwidth > previous) {
        byHeight[variant.height] = variant.bandwidth;
      }
    }
    final heights = byHeight.keys.toList()..sort();
    return [
      for (final height in heights)
        StreamRendition(height: height, bitrate: byHeight[height]!),
    ];
  }

  /// Audio tracks deduplicated by key: the same language can appear in more
  /// than one audio group and is still one choice.
  static List<StreamAudioTrack> _audioTracks(List<HlsAudioRendition> audio) {
    final seen = <String>{};
    final tracks = <StreamAudioTrack>[];
    for (final rendition in audio) {
      final key = rendition.key;
      if (key.isEmpty || !seen.add(key)) continue;
      tracks.add(
        StreamAudioTrack(
          key: key,
          label: rendition.label,
          language: rendition.language,
          original: rendition.original,
        ),
      );
    }
    return tracks;
  }

  /// The H.264 variant at [height]; when the master has no rendition at that
  /// exact height, the closest lower one, else the lowest available. Only
  /// called when the master has at least one H.264 variant.
  static _Variant _chooseAtHeight(List<_Variant> variants, int height) {
    final avc = variants
        .where((variant) => variant.codecRank == _codecRankAvc1)
        .toList();
    final sized = avc.where((variant) => variant.height > 0).toList();
    if (sized.isEmpty) return _choose(avc.isEmpty ? variants : avc);
    final heights = sized.map((variant) => variant.height).toSet().toList()
      ..sort();
    final int target;
    if (heights.contains(height)) {
      target = height;
    } else {
      final below = heights.where((value) => value < height);
      target = below.isNotEmpty ? below.last : heights.first;
    }
    return sized
        .where((variant) => variant.height == target)
        .reduce((a, b) => b.bandwidth > a.bandwidth ? b : a);
  }

  /// Bytes read from a playlist to estimate the throughput. A long video's
  /// playlist lists every segment and is over a megabyte: reading all of it
  /// just to time it would delay the start it is meant to speed up.
  static const _probeBytes = 128 * 1024;

  /// Throughput of a real media download: the beginning of the lightest
  /// variant's playlist, which lives on the same CDN as the segments.
  Future<int> _measure(
    List<_Variant> candidates,
    int masterBytes,
    String language,
  ) async {
    final cached = _speedCache.fresh(_clock());
    if (cached != null) return cached;
    final startedAt = _clock();
    final lightest = candidates.reduce(
      (a, b) => b.bandwidth < a.bandwidth ? b : a,
    );
    var bytes = masterBytes;
    try {
      final request = http.Request('GET', lightest.uri)
        ..headers.addAll(_headers(language));
      final response = await _client.send(request).timeout(timeout);
      if (response.statusCode == 200) {
        await for (final chunk in response.stream) {
          bytes += chunk.length;
          if (bytes >= _probeBytes) break;
        }
      }
    } on Object {
      // Keep the master sample; it is small but better than nothing.
    }
    final micros = _clock().difference(startedAt).inMicroseconds;
    if (micros <= 0) return fallbackBitsPerSecond * 10;
    final bitsPerSecond = (bytes * 8 * 1000000 / micros).round();
    // A sample that only covers the master measures latency, not speed.
    if (bytes > masterBytes + 4096) {
      _speedCache.store(bitsPerSecond, _clock());
    }
    return bitsPerSecond;
  }

  /// Highest resolution that fits, then the heaviest rendition at it.
  ///
  /// Choosing by bitrate alone can pick a 240p rendition with a bigger
  /// bitrate than a 360p one, or leave a higher resolution in the ladder for a
  /// player that picks by picture size. H.264 comes first among renditions of
  /// the same size: YouTube serves VP9/AV1 over HLS as fragmented MP4 with an
  /// `EXT-X-MAP` init segment, and the local segment server is built around
  /// MPEG-TS.
  static _Variant _choose(List<_Variant> candidates) {
    final avc = candidates
        .where((variant) => variant.codecRank == _codecRankAvc1)
        .toList();
    final pool = avc.isNotEmpty ? avc : candidates;
    final sized = pool.where((variant) => variant.height > 0).toList();
    if (sized.isEmpty) {
      return pool.reduce((a, b) => b.bandwidth > a.bandwidth ? b : a);
    }
    final tallest = sized
        .map((variant) => variant.height)
        .reduce((a, b) => a > b ? a : b);
    return sized
        .where((variant) => variant.height == tallest)
        .reduce((a, b) => b.bandwidth > a.bandwidth ? b : a);
  }

  List<_Variant> _parseVariants(List<String> lines, Uri base) {
    final variants = <_Variant>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
      final bandwidth =
          int.tryParse(
            RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1) ?? '',
          ) ??
          0;
      final resolution = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
      final height = int.tryParse(resolution?.group(2) ?? '') ?? 0;
      final uriIndex = lines.indexWhere(
        (candidate) =>
            candidate.trim().isNotEmpty && !candidate.trim().startsWith('#'),
        index + 1,
      );
      if (uriIndex < 0) continue;
      final uri = Uri.tryParse(lines[uriIndex].trim());
      if (uri == null) continue;
      final codecs = RegExp(r'CODECS="([^"]*)"').firstMatch(line)?.group(1);
      final codec = (codecs ?? '').split(',').first.toLowerCase();
      final rank = codec.startsWith('avc1') || codec.contains('h264')
          ? _codecRankAvc1
          : codec.startsWith('vp9') || codec.contains('vp09')
          ? 2
          : codec.startsWith('av01')
          ? 1
          : 0;
      variants.add(
        _Variant(
          bandwidth: bandwidth,
          height: height,
          codecRank: rank,
          uri: base.resolveUri(uri),
          audioGroup: RegExp(r'AUDIO="([^"]*)"').firstMatch(line)?.group(1),
        ),
      );
    }
    return variants;
  }

  /// Normalizes the caller's language, falling back to the application's.
  String _language(String? code) {
    final value = (code ?? '').trim().toLowerCase().replaceAll('_', '-');
    if (value.isEmpty || value == 'system') return fallbackLanguageCode;
    return value;
  }

  /// Primary language subtag, e.g. `it` for `it-IT`.
  static String _primary(String language) => language.split('-').first;

  /// Region for `gl` and `Accept-Language`, e.g. `IT` for `it`.
  static String _region(String language) {
    final parts = language.split('-');
    if (parts.length > 1) return parts.last.toUpperCase();
    return _regionFor(_primary(language));
  }

  /// Language of every YouTube request: the application's, never English by
  /// default. The watch page and the playlists go out with the same value as
  /// the player context, so YouTube does not answer an English client.
  Map<String, String> _headers(String language) {
    final primary = _primary(language);
    final region = _region(language);
    return {
      'user-agent': userAgent,
      'cookie': _consentCookie,
      'accept-language': '$primary-$region,$primary;q=0.9',
    };
  }

  Future<_PageConfig?> _pageConfig(String videoId, String language) async {
    final response = await _client
        .get(
          Uri.parse('https://www.youtube.com/watch?v=$videoId'),
          headers: _headers(language),
        )
        .timeout(timeout);
    if (response.statusCode != 200) return null;
    final html = response.body;
    final apiKey = _pick(html, 'INNERTUBE_API_KEY');
    if (apiKey == null) return null;
    return _PageConfig(
      apiKey: apiKey,
      visitorData: _pick(html, 'VISITOR_DATA'),
    );
  }

  Future<Map<String, dynamic>?> _player(
    String videoId,
    _PageConfig config, {
    required String language,
  }) async {
    final primary = _primary(language);
    final body = jsonEncode({
      'context': {
        'client': {
          'clientName': 'VISIONOS',
          'clientVersion': '1.02',
          'deviceMake': 'Apple',
          'deviceModel': 'RealityDevice17,1',
          'userAgent': userAgent,
          'osName': 'visionOS',
          'osVersion': '26.5.23O471',
          'hl': primary,
          'gl': _region(language),
          if (config.visitorData != null) 'visitorData': config.visitorData,
        },
      },
      'videoId': videoId,
      'contentCheckOk': true,
      'racyCheckOk': true,
    });
    final response = await _client
        .post(
          Uri.parse(
            'https://www.youtube.com/youtubei/v1/player?key=${config.apiKey}',
          ),
          headers: {
            'content-type': 'application/json',
            'x-youtube-client-name': '101',
            'x-youtube-client-version': '1.02',
            'origin': 'https://www.youtube.com',
            'user-agent': userAgent,
            'cookie': _consentCookie,
            'x-goog-visitor-id': config.visitorData ?? '',
          },
          body: body,
        )
        .timeout(timeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) return null;
    return decoded;
  }

  static String _regionFor(String language) => switch (language) {
    'it' => 'IT',
    'de' => 'DE',
    'es' => 'ES',
    'fr' => 'FR',
    'pt' => 'PT',
    'ja' => 'JP',
    'ko' => 'KR',
    _ => 'US',
  };

  static String? _pick(String html, String key) {
    final match = RegExp('"$key":"([^"]+)"').firstMatch(html);
    return match?.group(1);
  }

  void close() {
    _closed = true;
    _client.close();
  }
}

const _codecRankAvc1 = 3;

class _Variant {
  const _Variant({
    required this.bandwidth,
    required this.height,
    required this.uri,
    this.codecRank = 0,
    this.audioGroup,
  });

  final int bandwidth;
  final int height;
  final int codecRank;
  final Uri uri;
  final String? audioGroup;
}

class _Selection {
  const _Selection({
    required this.bitsPerSecond,
    required this.quality,
    this.renditions = const [],
    this.audioTracks = const [],
    this.activeRenditionHeight,
    this.activeAudioTrackKey,
  });

  /// The master playlist is unreadable: cap it anyway, so the player does not
  /// fall back to picking its top variant.
  const _Selection.unmeasured()
    : bitsPerSecond = VisionOsHls.fallbackBitsPerSecond,
      quality = 'HLS',
      renditions = const [],
      audioTracks = const [],
      activeRenditionHeight = null,
      activeAudioTrackKey = null;

  /// The manifest is not a master playlist; nothing to select or filter.
  const _Selection.notMaster()
    : bitsPerSecond = null,
      quality = 'HLS',
      renditions = const [],
      audioTracks = const [],
      activeRenditionHeight = null,
      activeAudioTrackKey = null;

  final int? bitsPerSecond;
  final String quality;
  final List<StreamRendition> renditions;
  final List<StreamAudioTrack> audioTracks;
  final int? activeRenditionHeight;
  final String? activeAudioTrackKey;
}

class _PageConfig {
  const _PageConfig({required this.apiKey, this.visitorData});

  final String apiKey;
  final String? visitorData;
}
