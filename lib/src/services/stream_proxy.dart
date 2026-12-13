import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Local loopback proxy for progressive media streams.
///
/// Some googlevideo URLs reject the request shapes a player normally uses:
/// `HEAD`, a `GET` without a `Range` header and an open-ended range
/// (`bytes=N-`) are answered with 403, while a bounded range
/// (`bytes=N-M`) is served with 206. libmpv/FFmpeg asks for open-ended ranges,
/// so those videos failed with "Failed to open" even after the stream was
/// resolved correctly.
///
/// This proxy sits between the player and the origin: the player only talks to
/// `127.0.0.1`, while every upstream request is a bounded range. Successive
/// bounded ranges are chained into a single continuous response, so the player
/// sees one stream rather than a new connection per chunk, and seeks keep their
/// absolute byte offsets. When a signed URL exhausts the window it serves, the
/// proxy asks for a fresh URL through [publish]'s `refresh` callback and
/// continues from the same offset.
class StreamProxy {
  StreamProxy({
    this.chunkSize = defaultChunkSize,
    this.prefetch = true,
    this.prefetchAfter = defaultPrefetchAfter,
    this.onLog,
  });

  /// Optional diagnostics sink, used by tests and ad-hoc probes.
  final void Function(String message)? onLog;

  /// Resolves the next signed URL while the current one is still serving
  /// bytes, so a window boundary does not stall the player.
  final bool prefetch;

  /// Bytes a URL serves before the next one is resolved in the background.
  /// The fresh URL is held until the current one refuses a range.
  final int prefetchAfter;

  static const defaultPrefetchAfter = 2 * 1024 * 1024;

  /// Bytes requested upstream per call.
  ///
  /// googlevideo serves only part of a file from one signed URL (a few MiB for
  /// audio, about fourteen for video here) and rejects any request past it with
  /// 403, so each call is kept small and chained with the next one.
  final int chunkSize;
  static const defaultChunkSize = 1024 * 1024;

  /// Smallest span used when the origin rejects a larger range.
  static const _minChunkSize = 64 * 1024;

  /// How many fresh URLs one client request may consume before giving up.
  static const _maxRefreshes = 3;

  /// Bytes the origin served before it refused, or null while it still serves.
  /// The page watches this to continue with a rendition that fits.
  int? get exhaustedAfter => _exhaustedAfter;
  int? _exhaustedAfter;

  HttpServer? _server;
  Future<HttpServer>? _starting;
  final _sources = <String, _Source>{};
  final _random = math.Random.secure();
  bool _closed = false;

  /// Base URI of the running proxy, or null before [publish] was called.
  Uri? get baseUri => _server == null
      ? null
      : Uri(scheme: 'http', host: '127.0.0.1', port: _server!.port);

  /// Registers [source] and returns the loopback URL the player should open.
  ///
  /// [refresh] is called when the origin refuses a range because the signed URL
  /// has served its window. It must return a freshly resolved URL for the same
  /// media, so playback continues without reopening the player.
  Future<Uri> publish(
    Uri source, {
    required String contentType,
    Future<Uri?> Function()? refresh,
    void Function(int servedBytes)? onExhausted,
  }) async {
    if (_closed) throw StateError('Stream proxy closed');
    final server = await (_server != null
        ? Future.value(_server!)
        : _starting ??= _bind());
    final token = _newToken();
    _sources[token] = _Source(
      source,
      contentType,
      refresh,
      (served) {
        _exhaustedAfter ??= served;
        onExhausted?.call(served);
      },
    );
    // A long session can re-resolve on every recovery; keep the registry small.
    while (_sources.length > 32) {
      _sources.remove(_sources.keys.first);
    }
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/stream/$token',
    );
  }

  Future<HttpServer> _bind() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(_handle, onError: (_) {});
    return server;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final source = _sourceFor(request.uri);
      if (source == null) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        return;
      }
      if (request.method == 'HEAD') {
        await _answerHead(response, source);
        return;
      }
      await _stream(request, response, source);
    } on Object catch (error) {
      // Headers may already be on the wire; the client re-requests what is
      // missing, so logging is enough here.
      _log('request failed: $error');
    } finally {
      // Closing twice is harmless; the response may already be done.
      await response.close().catchError((_) {});
    }
  }

  _Source? _sourceFor(Uri uri) {
    final segments = uri.pathSegments;
    if (segments.length != 2 || segments.first != 'stream') return null;
    return _sources[segments.last];
  }

  Future<void> _answerHead(HttpResponse response, _Source source) async {
    final client = HttpClient()..idleTimeout = const Duration(seconds: 30);
    try {
      final result = await _requestRange(client, source, 0, chunkSize - 1);
      final origin = result.response;
      if (origin == null) {
        response.statusCode = result.status ?? HttpStatus.forbidden;
        return;
      }
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        origin.headers.value(HttpHeaders.contentTypeHeader) ??
            source.contentType,
      );
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final total = source.total ?? _totalOf(origin) ?? _lengthOf(origin);
      response.statusCode = HttpStatus.ok;
      if (total != null) response.contentLength = total;
      await origin.listen(null).cancel();
    } finally {
      client.close();
    }
  }

  /// Streams the requested slice as one continuous response, chaining bounded
  /// upstream ranges.
  Future<void> _stream(
    HttpRequest request,
    HttpResponse response,
    _Source source,
  ) async {
    final client = HttpClient()..idleTimeout = const Duration(seconds: 30);
    try {
      final wanted = _clientRange(
        request.headers.value(HttpHeaders.rangeHeader),
        source,
      );
      if (wanted == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${source.total ?? '*'}',
        );
        return;
      }
      var cursor = wanted.start;
      var started = false;
      var written = 0;
      var refused = 0;
      while (true) {
        final remaining = wanted.end == null ? null : wanted.end! - cursor + 1;
        if (remaining != null && remaining <= 0) break;
        if (prefetch) source.considerPrefetch(prefetchAfter);
        final span = math.min<int>(chunkSize, remaining ?? chunkSize);
        final result = await _requestRange(
          client,
          source,
          cursor,
          cursor + span - 1,
        );
        final origin = result.response;
        if (origin == null) {
          refused = result.status ?? HttpStatus.forbidden;
          break;
        }
        if (!started) {
          started = true;
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentTypeHeader,
            origin.headers.value(HttpHeaders.contentTypeHeader) ??
                source.contentType,
          );
          response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          final total = source.total ?? _totalOf(origin);
          if (total != null) source.total = total;
          if (total != null) {
            final end = wanted.end == null
                ? total - 1
                : math.min(wanted.end!, total - 1);
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes ${wanted.start}-$end/$total',
            );
          }
        }
        var served = 0;
        try {
          await for (final chunk in origin) {
            final allowed = wanted.end == null
                ? chunk.length
                : math.min<int>(chunk.length, wanted.end! - cursor + 1);
            if (allowed <= 0) break;
            response.add(
              allowed == chunk.length ? chunk : chunk.sublist(0, allowed),
            );
            await response.flush();
            cursor += allowed;
            served += allowed;
            if (wanted.end != null && cursor > wanted.end!) break;
          }
        } on Object catch (error) {
          _log('client stopped at $cursor: $error');
          break;
        }
        written += served;
        source.noteServed(served);
        if (served == 0) break;
        if (wanted.end != null && cursor > wanted.end!) break;
        if (source.total != null && cursor >= source.total!) break;
      }
      if (!started) {
        response.statusCode = refused == 0 ? HttpStatus.badGateway : refused;
        _log('no data for ${wanted.start}: ${response.statusCode}');
        return;
      }
      _log('served $written bytes from ${wanted.start}');
    } finally {
      client.close();
    }
  }

  /// Requests `start-end` upstream, shrinking the span and refreshing the
  /// signed URL while the origin refuses it.
  Future<_RangeResult> _requestRange(
    HttpClient client,
    _Source source,
    int start,
    int end,
  ) async {
    final total = source.total;
    if (total != null && start > total - 1) {
      return const _RangeResult.refused(HttpStatus.forbidden);
    }
    // Once a refresh could not unblock an offset, later offsets need no new
    // resolution attempt: the origin has nothing more to give for this media.
    if (source.isExhaustedAt(start)) {
      return const _RangeResult.refused(HttpStatus.forbidden);
    }
    var last = end;
    if (total != null) last = math.min(last, total - 1);
    var refreshes = 0;
    while (true) {
      final upstream = await client.openUrl('GET', source.uri);
      upstream.headers.set(HttpHeaders.userAgentHeader, 'Expeditus/1.0');
      // Byte offsets must match the media: never let the origin compress.
      upstream.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      upstream.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$last');
      final response = await upstream.close();
      source.learnTotal(response.headers.value(HttpHeaders.contentRangeHeader));
      if (response.statusCode != HttpStatus.forbidden) {
        final contentRange =
            response.headers.value(HttpHeaders.contentRangeHeader);
        _log('$start-$last -> ${response.statusCode} $contentRange');
        // A 200 to a ranged request would carry bytes from the file start and
        // would corrupt the offsets the player is tracking.
        if (response.statusCode == HttpStatus.ok && start > 0) {
          _log('refusing a 200 to a ranged request at $start');
          await response.listen(null).cancel();
          source.markExhausted(start);
          return const _RangeResult.refused(HttpStatus.forbidden);
        }
        return _RangeResult.response(response);
      }
      // A smaller span may still fit the part of the window that is left.
      final span = last - start + 1;
      if (span > _minChunkSize) {
        await response.listen(null).cancel();
        last = math.min<int>(last, start + math.max<int>(_minChunkSize, span ~/ 2) - 1);
        continue;
      }
      if (refreshes >= _maxRefreshes) {
        _log('403 at $start-$last, no refresh left (refreshes=$refreshes)');
        source.markExhausted(start);
        return _RangeResult.refused(response.statusCode);
      }
      refreshes++;
      await response.listen(null).cancel();
      _log('403 at $start-$last, needing a fresh URL (#$refreshes)');
      if (!await source.refreshNow()) {
        source.markExhausted(start);
        return _RangeResult.refused(HttpStatus.forbidden);
      }
      source.clearExhausted();
      final freshTotal = source.total;
      if (freshTotal != null && start > freshTotal - 1) {
        source.markExhausted(start);
        return const _RangeResult.refused(HttpStatus.forbidden);
      }
      last = freshTotal != null ? math.min<int>(end, freshTotal - 1) : end;
    }
  }

  /// The slice the client asked for, clamped to the known size.
  _WantedRange? _clientRange(String? header, _Source source) {
    final total = source.total;
    int clamp(int value) => total == null ? value : math.min(value, total - 1);
    if (header == null) return _WantedRange(0, total == null ? null : total - 1);
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header.trim());
    if (match == null) {
      return _WantedRange(0, total == null ? null : total - 1);
    }
    final rawStart = match.group(1)!;
    final rawEnd = match.group(2)!;
    if (rawStart.isEmpty) {
      final suffix = int.tryParse(rawEnd);
      if (total == null || suffix == null || suffix <= 0) return null;
      return _WantedRange(math.max(0, total - suffix), total - 1);
    }
    final start = int.parse(rawStart);
    if (total != null && start > total - 1) return null;
    final end = rawEnd.isEmpty ? null : clamp(int.parse(rawEnd));
    if (end != null && end < start) return null;
    return _WantedRange(start, end);
  }

  static int? _totalOf(HttpClientResponse response) {
    final contentRange = response.headers.value(HttpHeaders.contentRangeHeader);
    if (contentRange == null) return null;
    final match = RegExp(r'/(\d+)\s*$').firstMatch(contentRange);
    return match == null ? null : int.parse(match.group(1)!);
  }

  static int? _lengthOf(HttpClientResponse response) {
    final contentRange = response.headers.value(HttpHeaders.contentRangeHeader);
    if (contentRange != null) {
      final match = RegExp(r'^bytes (\d+)-(\d+)/').firstMatch(contentRange);
      if (match != null) {
        return int.parse(match.group(2)!) - int.parse(match.group(1)!) + 1;
      }
    }
    final raw = response.headers.value(HttpHeaders.contentLengthHeader);
    return raw == null ? null : int.tryParse(raw);
  }

  void _log(String message) => onLog?.call(message);

  String _newToken() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  Future<void> close() async {
    _closed = true;
    _sources.clear();
    final server = _server;
    _server = null;
    _starting = null;
    await server?.close(force: true);
  }
}

class _Source {
  _Source(this.uri, this.contentType, this._refresh, this._onExhausted)
    : total = int.tryParse(uri.queryParameters['clen'] ?? '');

  Uri uri;
  final String contentType;
  final Future<Uri?> Function()? _refresh;

  /// Called once when this media cannot be served past the signed URL window,
  /// so the caller can continue with a rendition that fits.
  final void Function(int servedBytes)? _onExhausted;
  bool _exhaustionReported = false;

  /// Total size. googlevideo URLs carry it in `clen`; otherwise it is learned
  /// from the first `content-range` response.
  int? total;

  /// Bytes this signed URL has served since the URL was (re)adopted.
  int _served = 0;

  /// Bytes this media has served in total, across adopted URLs. This is the
  /// allowance the origin granted before refusing, which is what the caller
  /// needs to pick a rendition that fits.
  int _servedTotal = 0;

  /// A URL resolved ahead of time, waiting to replace [uri].
  Uri? _pendingUri;
  int? _pendingTotal;
  Future<bool>? _prefetching;

  /// Offset from which a refresh could not unblock the stream. Requests at or
  /// past it fail fast instead of resolving the video again on every attempt.
  int? _exhaustedFrom;

  bool isExhaustedAt(int start) =>
      _exhaustedFrom != null && start >= _exhaustedFrom!;

  void markExhausted(int start) {
    final current = _exhaustedFrom;
    _exhaustedFrom = current == null || start < current ? start : current;
    if (_exhaustionReported) return;
    _exhaustionReported = true;
    _onExhausted?.call(_servedTotal);
  }

  void clearExhausted() => _exhaustedFrom = null;

  void noteServed(int bytes) {
    _served += bytes;
    _servedTotal += bytes;
  }

  /// Starts resolving the next URL once this one has served [after] bytes.
  ///
  /// The signed URL may refuse the next range at any point, and resolving a
  /// replacement takes a moment; the fresh URL is held until it is needed, so
  /// the boundary costs one round trip instead of a full resolution.
  void considerPrefetch(int after) {
    if (_refresh == null ||
        _prefetching != null ||
        _pendingUri != null ||
        _served < after) {
      return;
    }
    _prefetching = _resolve();
    // Keep the future only while it runs; the URL itself is the hand-off.
    unawaited(
      _prefetching!.whenComplete(() {
        if (_prefetching != null && _pendingUri == null) _prefetching = null;
      }),
    );
  }

  Future<bool> _resolve() async {
    final refresh = _refresh;
    if (refresh == null) return false;
    final fresh = await refresh();
    if (fresh == null) return false;
    _pendingUri = fresh;
    _pendingTotal = int.tryParse(fresh.queryParameters['clen'] ?? '');
    return true;
  }

  /// Makes the prefetched URL current. Returns false when none is ready.
  bool adoptPending() {
    final fresh = _pendingUri;
    if (fresh == null) return false;
    uri = fresh;
    _pendingUri = null;
    final pendingTotal = _pendingTotal;
    _pendingTotal = null;
    if (pendingTotal != null) total = pendingTotal;
    _served = 0;
    _prefetching = null;
    return true;
  }

  /// Uses a prefetched URL when there is one, otherwise resolves one now.
  Future<bool> refreshNow() async {
    final running = _prefetching;
    if (running != null) await running;
    if (adoptPending()) return true;
    final resolved = await _resolve();
    return resolved && adoptPending();
  }

  void learnTotal(String? contentRange) {
    if (total != null || contentRange == null) return;
    final match = RegExp(r'/(\d+)\s*$').firstMatch(contentRange);
    if (match != null) total = int.parse(match.group(1)!);
  }
}

class _RangeResult {
  const _RangeResult.response(HttpClientResponse this.response) : status = null;

  const _RangeResult.refused(int this.status) : response = null;

  final HttpClientResponse? response;
  final int? status;
}

class _WantedRange {
  const _WantedRange(this.start, this.end);

  final int start;
  final int? end;
}
