import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:expeditus/src/services/stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

/// A local stand-in for googlevideo that behaves like the host does for the
/// affected videos: `HEAD`, no `Range` and open-ended ranges answer 403, a
/// bounded range answers 206.
class _Origin {
  _Origin(this.total, {List<String>? events})
    : events = events ?? <String>[];

  final int total;
  final requests = <({String method, String? range})>[];
  int served = 0;
  int budget = 0; // 0 = unlimited
  /// Order of interesting events, for prefetch assertions.
  final List<String> events;
  /// The origin refuses any range whose end reaches this offset, like the
  /// per-URL window googlevideo has. 0 = unlimited.
  int refuseEndAt = 0;
  late HttpServer _server;

  Uri get uri => Uri.parse('http://127.0.0.1:${_server.port}/videoplayback');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      requests.add((method: request.method, range: range));
      final match = range == null
          ? null
          : RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range);
      final pastWindow = match != null &&
          refuseEndAt > 0 &&
          int.parse(match.group(2)!) >= refuseEndAt;
      final refused = request.method != 'GET' ||
          match == null ||
          (budget > 0 && served >= budget) ||
          pastWindow;
      if (refused) events.add('refused');
      if (refused) {
        request.response.statusCode = HttpStatus.forbidden;
        request.response.contentLength = 0;
        await request.response.close();
        return;
      }
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      final bytes = Uint8List.fromList(
        List<int>.generate(end - start + 1, (i) => (start + i) % 251),
      );
      served += bytes.length;
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$total',
      );
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'video/mp4',
      );
      request.response.contentLength = bytes.length;
      request.response.add(bytes);
      await request.response.close();
    });
  }

  Future<void> stop() => _server.close(force: true);
}

Future<({int status, List<int> body, Map<String, String> headers})> _fetch(
  Uri uri, {
  String? range,
  String method = 'GET',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(method, uri);
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final body = <int>[];
    await for (final chunk in response) {
      body.addAll(chunk);
    }
    return (
      status: response.statusCode,
      body: body,
      headers: {
        for (final name in [
          HttpHeaders.contentTypeHeader,
          HttpHeaders.contentRangeHeader,
          HttpHeaders.contentLengthHeader,
        ])
          if (response.headers.value(name) != null)
            name: response.headers.value(name)!,
      },
    );
  } finally {
    client.close();
  }
}

void main() {
  late _Origin origin;
  late StreamProxy proxy;

  setUp(() async {
    origin = _Origin(20000);
    await origin.start();
    proxy = StreamProxy(chunkSize: 1000);
  });

  tearDown(() async {
    await proxy.close();
    await origin.stop();
  });

  test('a request without Range streams the file as one response', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');

    final response = await _fetch(local);

    expect(response.status, 206);
    expect(response.headers['content-range'], 'bytes 0-19999/20000');
    expect(response.headers['content-type'], 'video/mp4');
    expect(response.body, hasLength(20000));
    // The body is contiguous even though it arrived in several bounded calls.
    expect(
      response.body.take(3).toList(),
      [0, 1, 2],
    );
    expect(response.body[19999], 19999 % 251);
    expect(
      origin.requests.map((r) => r.range),
      containsAll(<String>['bytes=0-999', 'bytes=1000-1999']),
    );
    expect(
      origin.requests.every((r) => r.method == 'GET'),
      isTrue,
      reason: 'no HEAD must reach the origin',
    );
  });

  test('an open-ended range streams to the end from the offset', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');

    final response = await _fetch(local, range: 'bytes=500-');

    expect(origin.requests.first.range, 'bytes=500-1499');
    expect(response.status, 206);
    expect(response.headers['content-range'], 'bytes 500-19999/20000');
    expect(response.body, hasLength(19500));
    expect(response.body.first, 500 % 251);
  });

  test('a bounded range is forwarded unchanged', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');

    await _fetch(local, range: 'bytes=1200-1400');

    expect(origin.requests.single.range, 'bytes=1200-1400');
  });

  test('a bounded range is served exactly, in chunked calls', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');

    final response = await _fetch(local, range: 'bytes=0-2499');

    expect(response.body, hasLength(2500));
    expect(response.headers['content-range'], 'bytes 0-2499/20000');
    expect(
      origin.requests.map((r) => r.range),
      ['bytes=0-999', 'bytes=1000-1999', 'bytes=2000-2499'],
    );
  });

  test('a suffix range is translated once the total is known', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');
    await _fetch(local); // learns the total from content-range
    origin.requests.clear();

    final response = await _fetch(local, range: 'bytes=-500');

    expect(origin.requests.first.range, 'bytes=19500-19999');
    expect(response.headers['content-range'], 'bytes 19500-19999/20000');
    expect(response.body, hasLength(500));
    expect(response.body.first, 19500 % 251);
  });

  test('HEAD reports the total without downloading the body', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');
    await _fetch(local); // learns the total
    origin.requests.clear();

    final response = await _fetch(local, method: 'HEAD');

    expect(response.status, 200);
    expect(response.headers['content-length'], '20000');
    expect(origin.requests.single.method, 'GET');
    expect(origin.requests.single.range, 'bytes=0-999');
  });

  test('an upstream rejection is passed through', () async {
    origin.budget = 0;
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');
    await _fetch(local);
    origin.budget = origin.served; // exhausted for the next call

    final response = await _fetch(local, range: 'bytes=1000-');

    expect(response.status, 403);
    expect(response.body, isEmpty);
  });

  test('the range is clamped so it never reaches EOF', () async {
    final wide = StreamProxy(chunkSize: 5000);
    addTearDown(wide.close);
    final local = await wide.publish(
      origin.uri.replace(queryParameters: {'clen': '1500'}),
      contentType: 'video/mp4',
    );

    await _fetch(local, range: 'bytes=0-');

    expect(origin.requests.single.range, 'bytes=0-1499');
  });

  test('a refused range is retried smaller until the origin accepts', () async {
    final big = _Origin(2 * 1000 * 1000);
    await big.start();
    addTearDown(big.stop);
    final adaptive = StreamProxy(chunkSize: 400 * 1024);
    addTearDown(adaptive.close);
    final local = await adaptive.publish(big.uri, contentType: 'video/mp4');
    await _fetch(local); // learns the total
    big.requests.clear();
    big.refuseEndAt = 100 * 1024; // this URL only serves a short window

    final response = await _fetch(local, range: 'bytes=0-');

    expect(response.status, 206);
    final spans = big.requests
        .map((r) => r.range!.replaceFirst('bytes=', '').split('-').map(int.parse).toList())
        .map((p) => p[1] - p[0] + 1)
        .toList();
    expect(spans.length, greaterThan(1), reason: 'must shrink, not give up');
    expect(spans.first, 400 * 1024);
    expect(spans.last, lessThan(spans.first));
    expect(response.headers['content-range'], 'bytes 0-1999999/2000000');
  });

  test('an exhausted window refreshes the URL and serves the range', () async {
    final fresh = _Origin(20000);
    await fresh.start();
    addTearDown(fresh.stop);
    var refreshes = 0;
    final local = await proxy.publish(
      origin.uri,
      contentType: 'video/mp4',
      refresh: () async {
        refreshes++;
        return fresh.uri;
      },
    );
    origin.refuseEndAt = 1; // this URL cannot serve anything

    final response = await _fetch(local, range: 'bytes=500-');

    expect(response.status, 206);
    expect(refreshes, 1);
    expect(fresh.requests.first.range, 'bytes=500-1499');
    expect(response.headers['content-range'], 'bytes 500-19999/20000');
    expect(response.body, hasLength(19500));
    expect(response.body.first, 500 % 251);
  });

  test('a seek beyond the window refreshes once and keeps the offset', () async {
    final fresh = _Origin(20000);
    await fresh.start();
    addTearDown(fresh.stop);
    var refreshes = 0;
    final local = await proxy.publish(
      origin.uri,
      contentType: 'video/mp4',
      refresh: () async {
        refreshes++;
        return fresh.uri;
      },
    );
    origin.refuseEndAt = 1;

    final response = await _fetch(local, range: 'bytes=15000-');

    expect(response.status, 206);
    expect(fresh.requests.first.range, 'bytes=15000-15999');
    expect(response.headers['content-range'], 'bytes 15000-19999/20000');
    expect(response.body, hasLength(5000));
    expect(refreshes, 1);
  });

  test('refresh attempts are bounded when it keeps failing', () async {
    var refreshes = 0;
    final local = await proxy.publish(
      origin.uri,
      contentType: 'video/mp4',
      refresh: () async {
        refreshes++;
        return origin.uri; // same URL, still refused
      },
    );
    origin.refuseEndAt = 1;

    final response = await _fetch(local, range: 'bytes=0-');

    expect(response.status, 403);
    expect(refreshes, lessThanOrEqualTo(3));
    expect(refreshes, greaterThanOrEqualTo(1));
  });

  test('an offset a refresh cannot unblock fails fast next time', () async {
    var refreshes = 0;
    final local = await proxy.publish(
      origin.uri,
      contentType: 'video/mp4',
      refresh: () async {
        refreshes++;
        return origin.uri; // the origin keeps refusing this offset
      },
    );
    origin.refuseEndAt = 1;

    expect((await _fetch(local, range: 'bytes=0-')).status, 403);
    final afterFirst = refreshes;
    expect(afterFirst, greaterThanOrEqualTo(1));

    expect((await _fetch(local, range: 'bytes=0-')).status, 403);
    expect(
      refreshes,
      afterFirst,
      reason: 'the same exhausted offset must not resolve the video again',
    );
  });

  test('the next URL is resolved before the current one runs out', () async {
    final events = <String>[];
    final first = _Origin(20000, events: events)..refuseEndAt = 8000;
    final second = _Origin(20000, events: events);
    for (final origin in [first, second]) {
      await origin.start();
      addTearDown(origin.stop);
    }
    proxy = StreamProxy(chunkSize: 1000, prefetchAfter: 2000);
    final local = await proxy.publish(
      first.uri,
      contentType: 'video/mp4',
      refresh: () async {
        events.add('refresh');
        return second.uri;
      },
    );

    final response = await _fetch(local, range: 'bytes=0-9999');

    expect(response.status, 206);
    expect(response.body, hasLength(10000));
    expect(
      events,
      containsAllInOrder(<String>['refresh', 'refused']),
      reason: 'the resolve must run while the current URL still serves',
    );
    expect(events.where((e) => e == 'refresh'), hasLength(1));
  });

  test('without prefetch the URL is resolved only after a refusal', () async {
    final events = <String>[];
    final fresh = _Origin(20000, events: events);
    await fresh.start();
    addTearDown(fresh.stop);
    final source = _Origin(20000, events: events);
    await source.start();
    addTearDown(source.stop);
    final noPrefetch = StreamProxy(
      chunkSize: 1000,
      prefetch: false,
    );
    addTearDown(noPrefetch.close);
    source.refuseEndAt = 4000;
    final local = await noPrefetch.publish(
      source.uri,
      contentType: 'video/mp4',
      refresh: () async {
        events.add('refresh');
        return fresh.uri;
      },
    );

    final response = await _fetch(local, range: 'bytes=0-5999');

    expect(response.status, 206);
    expect(response.body, hasLength(6000));
    expect(
      events,
      containsAllInOrder(<String>['refused', 'refresh']),
      reason: 'without prefetch the wait happens on the refusal',
    );
    expect(events.where((e) => e == 'refresh'), hasLength(1));
  });

  test('an unknown token is a 404', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');
    final unknown = local.replace(path: '/stream/nope');

    expect((await _fetch(unknown)).status, 404);
  });

  test('a non-GET method is rejected without touching the origin', () async {
    final local = await proxy.publish(origin.uri, contentType: 'video/mp4');

    expect((await _fetch(local, method: 'PUT')).status, 405);
    expect(origin.requests, isEmpty);
  });

  test('the base URI stays on loopback', () async {
    await proxy.publish(origin.uri, contentType: 'video/mp4');

    expect(proxy.baseUri!.host, '127.0.0.1');
    expect(proxy.baseUri!.port, isPositive);
  });

  test('publish rejects after close', () async {
    await proxy.close();

    expect(
      () => proxy.publish(origin.uri, contentType: 'video/mp4'),
      throwsStateError,
    );
  });

  test('different sources get different loopback URLs', () async {
    final first = await proxy.publish(origin.uri, contentType: 'video/mp4');
    final second = await proxy.publish(
      origin.uri.replace(queryParameters: {'itag': '140'}),
      contentType: 'audio/mp4',
    );

    expect(first, isNot(second));
    expect(jsonEncode(first.path), isNot(jsonEncode(second.path)));
  });
}
