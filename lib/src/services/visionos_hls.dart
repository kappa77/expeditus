import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'stream_resolver.dart';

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
/// group and every segment itself.
class VisionOsHls {
  VisionOsHls({http.Client? client, this.timeout = const Duration(seconds: 15)})
    : _client = client ?? http.Client();

  final http.Client _client;
  final Duration timeout;
  bool _closed = false;

  /// User agent the media requests must carry. googlevideo refuses ffmpeg's
  /// own agent, so the player is given this one with the HLS manifest.
  static const userAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  static const _consentCookie =
      'SOCS=CAISFAgDEgoxMDQxNTY0MDg4GgJlbiABGgYIgMD32AY';

  /// Returns the HLS manifest for [videoId], or null when this client cannot
  /// offer one (age gates, premieres, unavailable videos).
  Future<ResolvedStream?> resolve(String videoId, {String? languageCode}) async {
    if (_closed) throw StateError('VisionOsHls is closed');
    final config = await _pageConfig(videoId);
    if (config == null) return null;
    final payload = await _player(videoId, config, languageCode: languageCode);
    if (payload == null) return null;
    final streaming = payload['streamingData'];
    if (streaming is! Map) return null;
    final hls = streaming['hlsManifestUrl'];
    if (hls is! String || hls.isEmpty) return null;
    final uri = Uri.tryParse(hls);
    if (uri == null || uri.host.isEmpty) return null;
    return ResolvedStream(
      url: uri,
      quality: _qualityLabel(streaming, languageCode),
      kind: 'hls',
    );
  }

  /// Highest rendition announced by the master playlist, when readable.
  ///
  /// The label is cosmetic: the player picks a variant. It is read from the
  /// adaptive formats because the manifest itself needs another request.
  String _qualityLabel(Map<dynamic, dynamic> streaming, String? languageCode) {
    final formats = streaming['adaptiveFormats'];
    var best = 0;
    if (formats is List) {
      for (final format in formats) {
        if (format is! Map) continue;
        final mime = format['mimeType'];
        if (mime is! String || !mime.startsWith('video/')) continue;
        final height = format['height'];
        if (height is int && height > best) best = height;
      }
    }
    return best > 0 ? '${best}p · HLS' : 'HLS';
  }

  Future<_PageConfig?> _pageConfig(String videoId) async {
    final response = await _client
        .get(
          Uri.parse('https://www.youtube.com/watch?v=$videoId'),
          headers: {
            'user-agent': userAgent,
            'cookie': _consentCookie,
            'accept-language': 'en-US,en;q=0.9',
          },
        )
        .timeout(timeout);
    if (response.statusCode != 200) return null;
    final html = response.body;
    final apiKey = _pick(html, 'INNERTUBE_API_KEY');
    if (apiKey == null) return null;
    return _PageConfig(apiKey: apiKey, visitorData: _pick(html, 'VISITOR_DATA'));
  }

  Future<Map<String, dynamic>?> _player(
    String videoId,
    _PageConfig config, {
    String? languageCode,
  }) async {
    final language = (languageCode ?? 'en').toLowerCase();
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
          'hl': language,
          'gl': _regionFor(language),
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

class _PageConfig {
  const _PageConfig({required this.apiKey, this.visitorData});

  final String apiKey;
  final String? visitorData;
}
