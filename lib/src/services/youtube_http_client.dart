import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// A [YoutubeHttpClient] that never sends `HEAD` to googlevideo.
///
/// `StreamClient.getManifest` validates a manifest by sending `HEAD` to the
/// first stream URL and treats a 403 as "the whole manifest is unusable"
/// (youtube_explode_dart 3.1.0, `stream_client.dart`). For some videos
/// googlevideo answers 403 to `HEAD` and to a `GET` without a `Range` header,
/// but serves a ranged `GET` with 206, which is exactly what a player does.
/// Because of that check those videos could not be played at all.
///
/// This client rewrites every `HEAD` into `GET` with `Range: bytes=0-0`,
/// reports the total size through `content-length` (the extractor also uses
/// `getContentLength` for formats without an inline size) and keeps the body
/// headers only, so the probe never downloads the media.
class RangedHeadHttpClient extends YoutubeHttpClient {
  RangedHeadHttpClient([super.httpClient]);

  @override
  Future<http.Response> head(Uri url, {Map<String, String>? headers}) async {
    final request = http.Request('GET', url);
    headers?.forEach((name, value) {
      request.headers.putIfAbsent(name, () => value);
    });
    request.headers['range'] = 'bytes=0-0';

    final response = await send(request);
    final body = await _readProbe(response);
    return http.Response.bytes(
      body,
      // 206 is the ranged GET that carries the probe; a caller of head()
      // expects HEAD semantics, so a satisfied probe reads as 200.
      response.statusCode == 206 ? 200 : response.statusCode,
      request: request,
      headers: _probeHeaders(response.headers),
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// Reads the probe body, capped so a server that ignores `Range` cannot make
  /// the probe download the whole media file.
  static Future<List<int>> _readProbe(http.StreamedResponse response) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      bytes.add(chunk);
      if (bytes.length >= _maxProbeBytes) break;
    }
    return bytes.takeBytes();
  }

  static Map<String, String> _probeHeaders(Map<String, String> headers) {
    final total = _totalLength(headers);
    if (total == null) return headers;
    return {
      for (final entry in headers.entries)
        if (entry.key.toLowerCase() != 'content-range') entry.key: entry.value,
      'content-length': '$total',
    };
  }

  /// For a 206 the total size is the last value of `content-range`
  /// (`bytes 0-0/18105813`), not the length of the single byte served.
  static int? _totalLength(Map<String, String> headers) {
    final range = headers['content-range'];
    final total = range == null ? null : _contentRangeTotal.firstMatch(range);
    if (total != null) return int.tryParse(total.group(1)!);
    return int.tryParse(headers['content-length'] ?? '');
  }

  static final _contentRangeTotal = RegExp(r'/(\d+)\s*$');
}

/// Upper bound for the bytes read while probing a stream URL.
const _maxProbeBytes = 16 * 1024;

