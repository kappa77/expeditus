import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'dlna_metadata.dart';

/// A local HTTP endpoint that makes a media stream reachable by a DLNA
/// renderer.
///
/// Remote streams are proxied instead of being sent directly because YouTube
/// URLs may be tied to the requesting IP. Downloaded files are served from
/// disk. HLS playlists are rewritten so variant playlists and segments keep
/// pointing at this server.
abstract class CastMediaServer {
  Future<Uri> start();

  Future<Uri> publishFile(File file, {required String contentType});

  Future<Uri> publishRemote(
    Uri source, {
    required String contentType,
    bool playlist = false,
    bool loopback = false,
    int? maxVariantBitrate,
  });

  void clearMedia();

  /// Whether a renderer has already requested [mediaUri] (or one of its HLS
  /// child URLs). Used to detect firewalls that block the local proxy.
  bool wasRequested(Uri mediaUri);

  Uri get baseUri;

  Future<void> close();
}

class CastMediaException implements Exception {
  const CastMediaException(this.message);

  final String message;

  @override
  String toString() => message;
}

class MediaServer implements CastMediaServer {
  MediaServer({
    Future<InternetAddress?> Function()? addressProvider,
    this.onLog,
    this.preferredAudioLanguage,
  }) : _addressProvider = addressProvider ?? defaultLanAddress;

  /// Language the player should hear. YouTube ships a dubbed track in the
  /// account's language and the original one; HLS marks neither as default, so
  /// the original is promoted when it can be recognised.
  final String? preferredAudioLanguage;

  final Future<InternetAddress?> Function() _addressProvider;

  /// Optional diagnostic sink for live troubleshooting.
  final void Function(String message)? onLog;
  final Map<String, _MediaEntry> _entries = {};
  final Set<String> _requested = {};
  final Random _random = Random.secure();

  HttpServer? _server;
  HttpClient? _httpClient;
  Uri? _baseUri;
  Uri? _loopbackBaseUri;
  Future<Uri>? _starting;

  static const int _maxPlaylistBytes = 8 * 1024 * 1024;

  @override
  Uri get baseUri {
    final uri = _baseUri;
    if (uri == null) {
      throw const CastMediaException('Media server not started.');
    }
    return uri;
  }

  /// Base URL on loopback, used by tests and diagnostics.
  Uri? get loopbackBaseUri => _loopbackBaseUri;

  bool get isRunning => _server != null;

  @override
  Future<Uri> start() {
    final existing = _baseUri;
    if (existing != null) return Future.value(existing);
    final pending = _starting;
    if (pending != null) return pending;
    final future = _start();
    _starting = future;
    return future.whenComplete(() {
      if (identical(_starting, future)) _starting = null;
    });
  }

  Future<Uri> _start() async {
    final address = await _addressProvider();
    if (address == null) {
      throw const CastMediaException(
        'No local network address found. Connect the PC to the same network as the device.',
      );
    }

    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    _httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 15)
      ..autoUncompress = false;

    _baseUri = Uri(scheme: 'http', host: address.address, port: server.port);
    _loopbackBaseUri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
    );
    _log('listening on $_baseUri');

    server.listen((request) {
      unawaited(_handle(request));
    }, onError: (_) {});

    return _baseUri!;
  }

  @override
  Future<Uri> publishFile(File file, {required String contentType}) async {
    await start();
    final length = await file.length();
    final token = _newToken();
    _entries[token] = _MediaEntry(
      file: file,
      length: length,
      contentType: contentType,
    );
    return _mediaUri(token, _extensionFor(contentType, playlist: false));
  }

  @override
  Future<Uri> publishRemote(
    Uri source, {
    required String contentType,
    bool playlist = false,
    bool loopback = false,
    int? maxVariantBitrate,
  }) async {
    await start();
    // Local playback goes through 127.0.0.1: an inbound rule on the LAN
    // address would need a firewall permission the player does not need.
    if (loopback) _useLoopback = true;
    return _registerRemote(
      source,
      contentType: contentType,
      playlist: playlist,
      maxVariantBitrate: maxVariantBitrate,
    );
  }

  @override
  void clearMedia() {
    _entries.clear();
    _requested.clear();
  }

  @override
  bool wasRequested(Uri mediaUri) {
    final segments = mediaUri.pathSegments;
    if (segments.isEmpty) return false;
    return _requested.contains(_tokenFromSegment(segments.last));
  }

  Uri _registerRemote(
    Uri source, {
    required String contentType,
    required bool playlist,
    bool segment = false,
    int? maxVariantBitrate,
  }) {
    final token = _newToken();
    _entries[token] = _MediaEntry(
      remote: source,
      contentType: contentType,
      playlist: playlist,
      segment: segment,
      maxVariantBitrate: maxVariantBitrate,
    );
    return _mediaUri(token, _extensionFor(contentType, playlist: playlist));
  }

  /// Address the media URLs advertise. Local playback uses loopback.
  bool _useLoopback = false;

  Uri _mediaUri(String token, String extension) {
    final base = _useLoopback ? (_loopbackBaseUri ?? baseUri) : baseUri;
    return base.replace(
      path: '/media/$token$extension',
      query: null,
      fragment: null,
    );
  }

  String _newToken() {
    final bytes = List<int>.generate(12, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    _log(
      '${request.method} ${request.uri} '
      'range=${request.headers.value(HttpHeaders.rangeHeader) ?? '-'}',
    );
    try {
      if (request.uri.path == '/health') {
        response.write('ok');
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }

      final segments = request.uri.pathSegments;
      if (segments.length < 2 || segments[0] != 'media') {
        response.statusCode = HttpStatus.notFound;
        return;
      }

      final token = _tokenFromSegment(segments[1]);
      final entry = _entries[token];
      if (entry == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      _requested.add(token);

      final file = entry.file;
      if (file != null) {
        await _serveFile(request, entry, file);
      } else {
        await _serveRemote(request, entry);
      }
    } on Object catch (error) {
      _log('error ${request.uri}: $error');
      try {
        response.statusCode = HttpStatus.badGateway;
        response.headers.contentType = ContentType.text;
        response.write('Stream unavailable.');
      } on Object {
        // The response may already be committed; nothing else to do.
      }
    } finally {
      try {
        await response.close();
      } on Object {
        // The client may have closed the connection first.
      }
      _log('${request.method} ${request.uri.path} -> ${response.statusCode}');
    }
  }

  Future<void> _serveFile(
    HttpRequest request,
    _MediaEntry entry,
    File file,
  ) async {
    final response = request.response;
    final length = entry.length ?? 0;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final range = rangeHeader == null ? null : _parseRange(rangeHeader, length);
    if (rangeHeader != null && range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      return;
    }

    response.headers.set(HttpHeaders.contentTypeHeader, entry.contentType);
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    _addDlnaHeaders(response);
    if (range != null) {
      response.statusCode = HttpStatus.partialContent;
      response.contentLength = range.length;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes ${range.start}-${range.end}/$length',
      );
    } else {
      response.contentLength = length;
    }

    if (request.method == 'HEAD' || length == 0) return;
    final start = range?.start ?? 0;
    final end = range == null ? length : range.end + 1;
    await response.addStream(file.openRead(start, end));
  }

  Future<void> _serveRemote(HttpRequest request, _MediaEntry entry) async {
    final source = entry.remote;
    final client = _httpClient;
    if (source == null || client == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      return;
    }

    // FFmpeg opens a master's variants one by one and, when they share a URL,
    // opens that URL once per variant: without a cache the same playlist is
    // downloaded again and again before a single segment is read.
    if (entry.playlist && request.method == 'GET') {
      final cached = entry.cachedPlaylist(DateTime.now());
      if (cached != null) {
        _servePlaylist(request.response, cached);
        return;
      }
    }

    // A HEAD on googlevideo can be rejected; a GET that we cancel right after
    // the headers is more reliable. The whole body is served only for GET.
    final upstreamMethod = request.method == 'HEAD' ? 'GET' : request.method;
    final upstreamRequest = await client.openUrl(upstreamMethod, source);
    upstreamRequest.headers.set(HttpHeaders.userAgentHeader, 'Expeditus/1.0');
    upstreamRequest.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    // googlevideo refuses open-ended ranges (`bytes=N-`) and a request with no
    // range at all, which is exactly what a media player sends. Ask for one
    // bounded window instead; the player simply makes the next request.
    if (entry.segment) {
      // A segment is read whole and cut here afterwards: the origin answers a
      // ranged segment request inconsistently (sometimes the whole segment,
      // sometimes the range), which would shift the offsets the player asked
      // for and truncate the stream.
      upstreamRequest.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=0-${_maxSegmentBytes - 1}',
      );
    } else if (!entry.playlist) {
      final bounded = _boundedUpstreamRange(
        request.headers.value(HttpHeaders.rangeHeader),
      );
      if (bounded != null) {
        upstreamRequest.headers.set(HttpHeaders.rangeHeader, bounded);
      }
    }

    final upstream = await upstreamRequest.close().timeout(
      const Duration(seconds: 15),
    );
    final upstreamType =
        upstream.headers.value(HttpHeaders.contentTypeHeader) ?? '';
    final isPlaylist = entry.playlist || _isPlaylist(upstreamType);
    _log(
      'upstream ${upstream.statusCode} $upstreamType '
      'len=${upstream.headers.value(HttpHeaders.contentLengthHeader) ?? '-'} '
      'playlist=$isPlaylist',
    );

    if (isPlaylist) {
      if (request.method == 'HEAD') {
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl',
        );
        await upstream.drain<void>();
        return;
      }
      final bytes = await _readLimited(upstream, _maxPlaylistBytes);
      var text = utf8.decode(bytes, allowMalformed: true);
      text = _preferOriginalAudio(text, source);
      final rewritten = utf8.encode(
        _rewritePlaylist(
          source,
          text,
          maxVariantBitrate: entry.maxVariantBitrate,
        ),
      );
      entry.storePlaylist(rewritten, DateTime.now());
      _servePlaylist(request.response, rewritten);
      return;
    }

    if (entry.segment) {
      await _serveSegment(request, upstream, entry);
      return;
    }

    final response = request.response;
    response.statusCode = upstream.statusCode;
    for (final name in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentLengthHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
      HttpHeaders.lastModifiedHeader,
      HttpHeaders.etagHeader,
    ]) {
      final value = upstream.headers.value(name);
      if (value == null) continue;
      if (name == HttpHeaders.contentTypeHeader && value.trim().isEmpty) {
        continue;
      }
      response.headers.set(name, value);
    }
    if (response.headers.value(HttpHeaders.contentTypeHeader) == null) {
      response.headers.set(HttpHeaders.contentTypeHeader, entry.contentType);
    }
    if (response.headers.value(HttpHeaders.acceptRangesHeader) == null) {
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }
    _addDlnaHeaders(response);

    if (request.method == 'HEAD') {
      // Cancel instead of downloading the body just to answer a HEAD.
      await upstream.listen(null).cancel();
      return;
    }
    await response.addStream(upstream);
  }

  /// Largest window requested from the origin in one go. googlevideo serves a
  /// signed URL only up to a point, so windows stay small.
  static const _upstreamWindow = 4 * 1024 * 1024;

  /// Turns what a player asks for into a bounded range googlevideo accepts.
  static String? _boundedUpstreamRange(String? header) {
    if (header == null) return 'bytes=0-${_upstreamWindow - 1}';
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) return 'bytes=0-${_upstreamWindow - 1}';
    final rawStart = match.group(1)!;
    final rawEnd = match.group(2)!;
    // A suffix range needs the total size, which is not known here.
    if (rawStart.isEmpty) return null;
    final start = int.parse(rawStart);
    final end = rawEnd.isEmpty
        ? start + _upstreamWindow - 1
        : min(int.parse(rawEnd), start + _upstreamWindow - 1);
    if (end < start) return null;
    return 'bytes=$start-$end';
  }

  /// Marks the audio track to play as the default one in a master playlist.
  ///
  /// YouTube publishes every rendition with `DEFAULT=NO,AUTOSELECT=YES`, so a
  /// player is free to pick the English auto-dub. The track to keep is, in
  /// order: the application language, the original track, the first rendition
  /// of the variant's group. A group can hold several languages, so choosing
  /// the group is not enough: both renditions must not stay selected.
  String _preferOriginalAudio(String text, Uri base) {
    if (!text.contains('#EXT-X-MEDIA') || !text.contains('TYPE=AUDIO')) {
      return text;
    }
    final lines = const LineSplitter().convert(text);
    final preferred = _preferredAudioLine(
      lines,
      variantGroup: null,
      language: preferredAudioLanguage,
    );
    if (preferred == null) return text;
    for (final index in _audioLines(lines)) {
      lines[index] = _withDefault(lines[index], index == preferred);
    }
    return lines.join('\n');
  }

  /// Indexes of the `#EXT-X-MEDIA` audio renditions.
  static List<int> _audioLines(List<String> lines) {
    final audio = <int>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      if (line.startsWith('#EXT-X-MEDIA') && line.contains('TYPE=AUDIO')) {
        audio.add(index);
      }
    }
    return audio;
  }

  /// The audio rendition to play.
  ///
  /// [language] wins, then the original track (`acont=original` in the
  /// rendition URI or `YT-EXT-XTAGS`), then the first rendition of
  /// [variantGroup]. Within the same group YouTube can list one rendition per
  /// language, so the choice is a line, not only a group id.
  int? _preferredAudioLine(
    List<String> lines, {
    required String? variantGroup,
    required String? language,
  }) {
    final audio = _audioLines(lines)
        .map((index) => (index: index, info: _audioInfo(lines[index])))
        .toList();
    if (audio.isEmpty) return null;
    final inGroup = variantGroup == null
        ? audio
        : audio.where((entry) => entry.info.group == variantGroup).toList();
    final preferred = language?.split('-').first.toLowerCase();
    bool matchesLanguage(({int index, _AudioInfo info}) entry) {
      final code = entry.info.language;
      if (preferred == null || code == null) return false;
      return code.split('-').first.toLowerCase() == preferred;
    }

    for (final entry in inGroup) {
      if (matchesLanguage(entry)) return entry.index;
    }
    for (final entry in audio) {
      if (matchesLanguage(entry)) return entry.index;
    }
    for (final entry in inGroup) {
      if (entry.info.original) return entry.index;
    }
    for (final entry in audio) {
      if (entry.info.original) return entry.index;
    }
    if (inGroup.isNotEmpty) return inGroup.first.index;
    return audio.first.index;
  }

  /// Group, language and whether a rendition is the original track.
  ///
  /// The URI itself carries `xtags=acont=original:lang=it` (URL-encoded) in
  /// the `sgoap` path segment, which is the only language marker YouTube puts
  /// in some manifests.
  static _AudioInfo _audioInfo(String line) {
    final group = RegExp(r'GROUP-ID="([^"]*)"').firstMatch(line)?.group(1);
    final language = RegExp(r'LANGUAGE="([^"]*)"').firstMatch(line)?.group(1);
    var original = false;
    final tags = RegExp(r'YT-EXT-XTAGS="([^"]*)"').firstMatch(line)?.group(1);
    if (tags != null) {
      try {
        original = utf8.decode(base64.decode(tags)).contains('original');
      } on Object {
        // A malformed tag is not a reason to stop.
      }
    }
    final uri = RegExp(r'URI="([^"]*)"').firstMatch(line)?.group(1);
    if (!original && uri != null) {
      try {
        final decoded = Uri.decodeComponent(uri);
        original = RegExp(r'xtags=acont=original').hasMatch(decoded);
      } on Object {
        // Fall through: no marker, no claim.
      }
    }
    return _AudioInfo(group: group, language: language, original: original);
  }

  /// Sets `DEFAULT=YES` on the preferred track and `DEFAULT=NO` on the rest.
  static String _withDefault(String line, bool isDefault) {
    final value = isDefault ? 'YES' : 'NO';
    if (RegExp(r'DEFAULT=(YES|NO)').hasMatch(line)) {
      return line.replaceFirst(RegExp(r'DEFAULT=(YES|NO)'), 'DEFAULT=$value');
    }
    return '$line,DEFAULT=$value';
  }

  /// Serves one HLS segment.
  ///
  /// googlevideo answers a range request for a segment with the whole segment
  /// and status 200, so forwarding it would give the player bytes from the
  /// beginning when it asked for an offset, corrupting the stream. A client
  /// asking for the whole segment therefore gets the origin body as it arrives
  /// (chunked): holding a multi-megabyte segment until it is complete delays
  /// both the first frame and every seek. A request that starts further in is
  /// buffered and cut, because the player must see the offsets it asked for.
  Future<void> _serveSegment(
    HttpRequest request,
    HttpClientResponse upstream,
    _MediaEntry entry,
  ) async {
    final header = request.headers.value(HttpHeaders.rangeHeader);
    final wanted = header == null
        ? null
        : _parseRange(header, _maxSegmentBytes);
    final whole = wanted == null || wanted.start == 0;
    _log('segment ${entry.contentType} range=${header ?? '-'} whole=$whole');
    final response = request.response;
    response.headers.set(HttpHeaders.contentTypeHeader, entry.contentType);
    // Segments are served whole, without range support: the origin answers a
    // ranged segment request inconsistently, and a partial reply makes the
    // player misread the init and media offsets (a fragmented-MP4 init was
    // reported as "partial file"). Players fetch the whole segment instead.
    response.headers.set(HttpHeaders.acceptRangesHeader, 'none');
    response.statusCode = HttpStatus.ok;
    if (!whole) {
      // A slice is rare and needs the whole body to cut it consistently.
      final bytes = await _readLimited(upstream, _maxSegmentBytes);
      final range = header == null ? null : _parseRange(header, bytes.length);
      if (range == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        return;
      }
      _log('segment ${entry.contentType} ${bytes.length}B (cut)');
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes ${range.start}-${range.end}/${bytes.length}',
      );
      response.contentLength = range.length;
      if (request.method != 'HEAD') {
        response.add(bytes.sublist(range.start, range.end + 1));
      }
      return;
    }
    if (request.method == 'HEAD') {
      await upstream.listen(null).cancel();
      return;
    }
    if (!_useLoopback) {
      final bytes = await _readLimited(upstream, _maxSegmentBytes);
      _log('segment ${entry.contentType} ${bytes.length}B');
      response.contentLength = bytes.length;
      response.add(bytes);
      return;
    }
    // Local playback reads the body while it arrives. Waiting for a whole
    // segment (a few MiB at 720p) delays the first frame and every seek.
    var served = 0;
    response.bufferOutput = false;
    await for (final chunk in upstream) {
      final allowed = min(chunk.length, _maxSegmentBytes - served);
      if (allowed <= 0) break;
      response.add(allowed == chunk.length ? chunk : chunk.sublist(0, allowed));
      await response.flush();
      served += allowed;
      if (served >= _maxSegmentBytes) break;
    }
    _log('segment ${entry.contentType} ${served}B (streamed)');
  }

  /// A single HLS segment is small; the cap keeps a hostile playlist from
  /// making the app buffer a whole file.
  static const _maxSegmentBytes = 32 * 1024 * 1024;

  String _rewritePlaylist(Uri base, String text, {int? maxVariantBitrate}) {
    final lines = const LineSplitter().convert(text);
    final plan = _masterPlan(lines, maxVariantBitrate);
    final variantUris = _variantUriLines(lines);
    final local = <String, Uri>{};
    Uri localFor(String line) {
      final resolved = base.resolve(line.trim());
      return local.putIfAbsent(
        resolved.toString(),
        () => _registerUrl(resolved),
      );
    }

    final output = <String>[];
    var variantsWritten = false;
    for (var index = 0; index < lines.length; index++) {
      final rawLine = lines[index];
      final line = rawLine.trim();
      if (line.isEmpty) {
        output.add(rawLine);
        continue;
      }
      if (_isVariantTag(line)) {
        final uriIndex = _nextUriLine(lines, index);
        if (uriIndex < 0) {
          output.add(line);
          continue;
        }
        if (plan == null) {
          output.add(line);
          output.add(localFor(lines[uriIndex]).toString());
          index = uriIndex;
          continue;
        }
        if (variantsWritten) {
          // All the published versions are written at the first tag.
          index = uriIndex;
          continue;
        }
        variantsWritten = true;
        // The chosen rendition first: mpv 0.36 (Windows) has no HLS variant
        // selection, it plays the first video track of the master, while newer
        // players pick the highest bandwidth, which is the chosen one too.
        final audioGroup = plan.audioGroup;
        for (final variant in plan.variants) {
          final tag = lines[variant.tagIndex].trim();
          output.add(
            audioGroup == null ? tag : _withAudioGroup(tag, audioGroup),
          );
          output.add(localFor(lines[variant.uriIndex]).toString());
        }
        index = uriIndex;
        continue;
      }
      if (variantUris.contains(index)) continue;
      if (line.startsWith('#EXT-X-MEDIA') && plan?.audioLineIndex != null) {
        // One rendition only. Every other language and every group no variant
        // references is a playlist libmpv keeps but never selects, and its
        // streams make the demuxer drop the whole stream once playback starts.
        if (index != plan!.audioLineIndex) continue;
        output.add(_rewriteTags(_withDefault(line, true), base));
        continue;
      }
      if (line.startsWith('#')) {
        output.add(_rewriteTags(line, base));
        continue;
      }
      output.add(_rewriteUrl(base, line));
    }
    return '${output.join('\n')}\n';
  }

  static Set<int> _variantUriLines(List<String> lines) {
    final indexes = <int>{};
    for (var index = 0; index < lines.length; index++) {
      if (!_isVariantTag(lines[index])) continue;
      final uriIndex = _nextUriLine(lines, index);
      if (uriIndex >= 0) indexes.add(uriIndex);
    }
    return indexes;
  }

  String _rewriteUrl(Uri base, String line) {
    final resolved = base.resolve(line.trim());
    if (!_isHttp(resolved)) return line;
    return _registerUrl(resolved).toString();
  }

  /// Rewrites every `URI="..."` attribute of a playlist tag.
  String _rewriteTags(String line, Uri base) {
    return line.replaceAllMapped(RegExp(r'URI="([^"]*)"'), (match) {
      final raw = match.group(1) ?? '';
      final resolved = base.resolve(raw);
      if (!_isHttp(resolved)) return 'URI="$raw"';
      return 'URI="${_registerUrl(resolved)}"';
    });
  }

  Uri _registerUrl(Uri resolved) {
    final playlist = _looksLikePlaylist(resolved);
    return _registerRemote(
      resolved,
      contentType: _contentTypeFor(resolved, playlist: playlist),
      playlist: playlist,
      segment: !playlist,
    );
  }

  static bool _isVariantTag(String line) =>
      line.trimLeft().startsWith('#EXT-X-STREAM-INF');

  /// The line after a variant tag holds its URI.
  static int _nextUriLine(List<String> lines, int tagIndex) {
    for (var index = tagIndex + 1; index < lines.length; index++) {
      final candidate = lines[index].trim();
      if (candidate.isEmpty || candidate.startsWith('#')) continue;
      return index;
    }
    return -1;
  }

  /// The variants to publish and the audio group they use.
  ///
  /// A player left alone opens every variant of a master to build its track
  /// list and starts with the highest bandwidth, fetching each variant's
  /// playlist first: a measured 2.8 MiB of playlists before the first segment
  /// on a ten minute video. Publishing only the rendition that fits the
  /// measured bandwidth removes that cost and makes the choice explicit.
  ///
  /// The audio group must be a single one for the same reason: a rendition no
  /// variant references ends up as a playlist whose streams libmpv discards.
  ///
  /// Null means "this is not a master playlist" or "no cap to apply".
  ({
    List<({int tagIndex, int uriIndex})> variants,
    int? audioLineIndex,
    String? audioGroup,
  })?
  _masterPlan(List<String> lines, int? maxVariantBitrate) {
    final variants =
        <({
          int tagIndex,
          int uriIndex,
          int bandwidth,
          int height,
          String? audioGroup,
        })>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (!_isVariantTag(line)) continue;
      final uriIndex = _nextUriLine(lines, index);
      if (uriIndex < 0) continue;
      final raw = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line)?.group(1);
      final size = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(line);
      variants.add((
        tagIndex: index,
        uriIndex: uriIndex,
        bandwidth: int.tryParse(raw ?? '') ?? 0,
        height: int.tryParse(size?.group(2) ?? '') ?? 0,
        audioGroup: RegExp(r'AUDIO="([^"]*)"').firstMatch(line)?.group(1),
      ));
    }
    if (variants.isEmpty || maxVariantBitrate == null) return null;
    // Lightest to heaviest, so the neighbour of the chosen one is adjacent.
    variants.sort((a, b) => a.bandwidth.compareTo(b.bandwidth));
    var chosen = variants.indexWhere(
      (variant) => variant.bandwidth > maxVariantBitrate,
    );
    if (chosen < 0) {
      chosen = variants.length - 1;
    } else if (chosen > 0) {
      chosen -= 1;
    }
    final selected = variants[chosen];
    // Exactly one rendition. An older libmpv (Windows ships 0.36) has no HLS
    // variant selection and plays the largest picture it finds in the master,
    // so any second rendition would decide the quality instead of the
    // bandwidth measurement.
    final keep = <({int tagIndex, int uriIndex})>[
      (tagIndex: selected.tagIndex, uriIndex: selected.uriIndex),
    ];
    final audioLine = _preferredAudioLine(
      lines,
      variantGroup: variants[chosen].audioGroup,
      language: preferredAudioLanguage,
    );
    return (
      variants: keep,
      audioLineIndex: audioLine,
      audioGroup: audioLine == null
          ? variants[chosen].audioGroup
          : _audioInfo(lines[audioLine]).group,
    );
  }

  /// Points a variant at [group], adding the attribute when it is missing.
  static String _withAudioGroup(String line, String group) {
    if (RegExp(r'AUDIO="[^"]*"').hasMatch(line)) {
      return line.replaceFirst(RegExp(r'AUDIO="[^"]*"'), 'AUDIO="$group"');
    }
    return '$line,AUDIO="$group"';
  }

  void _servePlaylist(HttpResponse response, List<int> body) {
    response.headers.set(
      HttpHeaders.contentTypeHeader,
      'application/vnd.apple.mpegurl',
    );
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    _addDlnaHeaders(response);
    response.contentLength = body.length;
    response.add(body);
  }

  void _log(String message) {
    final callback = onLog;
    if (callback != null) callback(message);
  }

  static void _addDlnaHeaders(HttpResponse response) {
    response.headers.set('contentFeatures.dlna.org', dlnaContentFeatures);
    response.headers.set('transferMode.dlna.org', 'Streaming');
  }

  static bool _isHttp(Uri uri) => uri.scheme == 'http' || uri.scheme == 'https';

  static bool _looksLikePlaylist(Uri uri) {
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m3u8') || path.endsWith('.m3u')) return true;
    return uri.query.toLowerCase().contains('m3u8');
  }

  static bool _isPlaylist(String contentType) {
    final type = contentType.toLowerCase();
    return type.contains('mpegurl') || type.contains('m3u8');
  }

  static String _contentTypeFor(Uri uri, {required bool playlist}) {
    if (playlist) return 'application/vnd.apple.mpegurl';
    // googlevideo keeps the real file name in the `file` query parameter
    // (`file=seg.ts`, `file=seg.mp4`, `file=init.mp4`), while the path is always
    // /videoplayback. The name decides TS versus fragmented MP4.
    final file = (uri.queryParameters['file'] ?? '').toLowerCase();
    if (file.endsWith('.ts')) return 'video/mp2t';
    if (file.endsWith('.m4s')) return 'video/mp4';
    if (file.endsWith('.m4a')) return 'audio/mp4';
    if (file.endsWith('.mp4')) {
      return file.contains('init') || file.contains('seg')
          ? 'video/mp4'
          : 'video/mp4';
    }
    final path = uri.path.toLowerCase();
    if (path.endsWith('.mp4') ||
        path.endsWith('.m4s') ||
        path.endsWith('.m4v')) {
      return 'video/mp4';
    }
    if (path.endsWith('.m4a')) return 'audio/mp4';
    if (path.endsWith('.aac')) return 'audio/aac';
    if (path.endsWith('.mp3')) return 'audio/mpeg';
    return 'video/mp2t';
  }

  static String _extensionFor(String contentType, {required bool playlist}) {
    if (playlist) return '.m3u8';
    final type = contentType.toLowerCase();
    if (type.startsWith('audio/mp4') || type.contains('m4a')) return '.m4a';
    if (type.startsWith('audio/')) return '.mp3';
    if (type.contains('mpegurl')) return '.m3u8';
    // HLS segments from YouTube are MPEG-TS. Serving them as .mp4 made ffmpeg
    // probe them as MP4 and fail on the first segment.
    if (type.contains('mp2t') || type.contains('mpegts')) return '.ts';
    return '.mp4';
  }

  static String _tokenFromSegment(String segment) {
    final dot = segment.indexOf('.');
    return dot < 0 ? segment : segment.substring(0, dot);
  }

  static _ByteRange? _parseRange(String header, int length) {
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null || length <= 0) return null;
    final rawStart = match.group(1) ?? '';
    final rawEnd = match.group(2) ?? '';
    if (rawStart.isEmpty && rawEnd.isEmpty) return null;

    if (rawStart.isEmpty) {
      final suffix = int.tryParse(rawEnd);
      if (suffix == null || suffix <= 0) return null;
      final start = max(0, length - suffix);
      return _ByteRange(start, length - 1);
    }

    final start = int.tryParse(rawStart);
    if (start == null || start < 0 || start >= length) return null;
    final requestedEnd = rawEnd.isEmpty ? length - 1 : int.tryParse(rawEnd);
    if (requestedEnd == null || requestedEnd < start) return null;
    return _ByteRange(start, min(requestedEnd, length - 1));
  }

  static Future<List<int>> _readLimited(
    HttpClientResponse response,
    int limit,
  ) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
      if (builder.length > limit) {
        throw const CastMediaException('Playlist too large.');
      }
    }
    return builder.takeBytes();
  }

  @override
  Future<void> close() async {
    final server = _server;
    _server = null;
    _starting = null;
    _baseUri = null;
    _loopbackBaseUri = null;
    _entries.clear();
    _requested.clear();
    _httpClient?.close(force: true);
    _httpClient = null;
    await server?.close(force: true);
  }

  /// Chooses a local IPv4 address, preferring private ranges over link-local
  /// and virtual adapter addresses.
  static Future<InternetAddress?> defaultLanAddress() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final candidates = <(InternetAddress, int)>[
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (!address.isLoopback)
            (address, _addressScore(address) + _interfaceScore(interface.name)),
    ];
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) => b.$2.compareTo(a.$2));
    return candidates.first.$1;
  }

  static int _interfaceScore(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('vethernet') ||
        lower.contains('hyper-v') ||
        lower.contains('vmware') ||
        lower.contains('virtualbox') ||
        lower.contains('tailscale') ||
        lower.contains('vpn') ||
        lower.contains('docker') ||
        lower.contains('wsl') ||
        // Android cellular, VPN and virtual interfaces.
        lower.contains('rmnet') ||
        lower.contains('ccmni') ||
        lower.contains('tun') ||
        lower.contains('ppp') ||
        lower.contains('dummy') ||
        lower.contains('sit')) {
      return -10;
    }
    if (lower.contains('wi-fi') || lower.contains('wifi')) return 3;
    // Android names the primary Wi-Fi interface "wlan0".
    if (lower.contains('wlan')) return 3;
    if (lower.contains('ethernet')) return 2;
    return 0;
  }

  static int _addressScore(InternetAddress address) {
    final bytes = address.rawAddress;
    if (bytes.length != 4) return 0;
    final first = bytes[0];
    final second = bytes[1];
    if (first == 192 && second == 168) return 4;
    if (first == 10) return 3;
    if (first == 172 && second >= 16 && second <= 31) return 2;
    if (first == 169 && second == 254) return 0;
    return 1;
  }
}

class _MediaEntry {
  _MediaEntry({
    this.file,
    this.remote,
    this.length,
    required this.contentType,
    this.playlist = false,
    this.segment = false,
    this.maxVariantBitrate,
  });

  /// A child of an HLS playlist. googlevideo serves those whole, ignoring a
  /// range, so the requested slice is cut here.

  final File? file;
  final Uri? remote;
  final int? length;
  final String contentType;
  final bool playlist;
  final bool segment;

  /// Highest HLS variant bandwidth this entry may publish. Every variant in
  /// the master is pointed at the matching rendition, so the player neither
  /// starts at the top quality nor downloads every rendition playlist.
  final int? maxVariantBitrate;

  /// Rewritten playlist body and when it was produced. A playlist that is
  /// opened once per variant must not be downloaded once per variant.
  List<int>? _playlistBody;
  DateTime? _playlistAt;

  static const playlistTtl = Duration(seconds: 60);

  List<int>? cachedPlaylist(DateTime now) {
    final body = _playlistBody;
    final at = _playlistAt;
    if (body == null || at == null) return null;
    if (now.difference(at) >= playlistTtl) return null;
    return body;
  }

  void storePlaylist(List<int> body, DateTime now) {
    _playlistBody = body;
    _playlistAt = now;
  }
}

class _AudioInfo {
  const _AudioInfo({this.group, this.language, this.original = false});

  final String? group;
  final String? language;
  final bool original;
}

class _ByteRange {
  const _ByteRange(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start + 1;
}
