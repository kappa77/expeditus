import 'dart:io';

import 'package:expeditus/src/services/cover_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

const _url = 'https://i.ytimg.com/vi/v1/hqdefault.jpg';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late List<Uri> urls;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('expeditus_covers_');
    urls = [];
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  CoverCache cacheFor(
    Directory dir, {
    int maxEntries = 200,
    Future<http.Response> Function(http.Request request)? respond,
    Future<Directory> Function()? directoryProvider,
  }) {
    final client = MockClient((request) async {
      urls.add(request.url);
      if (respond != null) return respond(request);
      return http.Response.bytes(const [1, 2, 3], 200);
    });
    return CoverCache(
      client: client,
      maxEntries: maxEntries,
      directoryProvider: directoryProvider ?? () async => dir,
    );
  }

  test('scarica una volta e poi serve il file dal disco', () async {
    final cache = cacheFor(temp);

    final first = await cache.ensure('v1', _url);
    expect(first, isNotNull);
    expect(await first!.exists(), isTrue);
    expect(await first.readAsBytes(), const [1, 2, 3]);

    final second = await cache.ensure('v1', _url);
    expect(second!.path, first.path);
    expect(urls, hasLength(1));

    final local = await cache.local('v1');
    expect(local!.path, first.path);
  });

  test('due richieste concorrenti condividono un solo download', () async {
    final client = MockClient((request) async {
      urls.add(request.url);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return http.Response.bytes(const [7], 200);
    });
    final cache = CoverCache(
      client: client,
      directoryProvider: () async => temp,
    );

    final files = await Future.wait([
      cache.ensure('v1', _url),
      cache.ensure('v1', _url),
    ]);

    expect(urls, hasLength(1));
    expect(files.first, isNotNull);
    expect(files[1]!.path, files.first!.path);
  });

  test('un errore HTTP non lascia file e non viene ritentato', () async {
    final cache = cacheFor(
      temp,
      respond: (_) async => http.Response('nope', 404),
    );

    expect(await cache.ensure('v1', _url), isNull);
    expect(await File(p.join(temp.path, 'v1.jpg')).exists(), isFalse);
    expect(await cache.ensure('v1', _url), isNull);
    expect(urls, hasLength(1));
  });

  test('una risposta non immagine non lascia una copertina rotta', () async {
    final cache = cacheFor(
      temp,
      respond: (_) async => http.Response(
        '<html>accedi al wifi</html>',
        200,
        headers: {'content-type': 'text/html'},
      ),
    );

    expect(await cache.ensure('v1', _url), isNull);
    expect(await File(p.join(temp.path, 'v1.jpg')).exists(), isFalse);
    expect(await cache.ensure('v1', _url), isNull);
    expect(urls, hasLength(1));
  });

  test('la cartella con più di maxEntries file espelle i più vecchi', () async {
    final cache = cacheFor(temp, maxEntries: 2);

    await cache.ensure('a', _url);
    await cache.ensure('b', _url);
    final a = File(p.join(temp.path, 'a.jpg'));
    final b = File(p.join(temp.path, 'b.jpg'));
    await a.setLastModified(DateTime(2020, 1, 1));
    await b.setLastModified(DateTime(2020, 1, 2));

    await cache.ensure('c', _url);

    final c = File(p.join(temp.path, 'c.jpg'));
    expect(await a.exists(), isFalse);
    expect(await b.exists(), isTrue);
    expect(await c.exists(), isTrue);
  });

  test('una cartella non scrivibile non fa esplodere la cache', () async {
    final cache = cacheFor(
      temp,
      directoryProvider: () async =>
          throw const FileSystemException('cartella non scrivibile'),
    );

    expect(await cache.ensure('v1', _url), isNull);
    expect(await cache.local('v1'), isNull);
  });

  test('gli id ostili restano dentro la cartella delle copertine', () async {
    final cache = cacheFor(temp);

    final file = await cache.ensure('../evil', _url);
    expect(file, isNotNull);
    expect(p.canonicalize(p.dirname(file!.path)), p.canonicalize(temp.path));

    final nested = await cache.ensure('../../x', _url);
    expect(nested, isNotNull);
    expect(p.canonicalize(p.dirname(nested!.path)), p.canonicalize(temp.path));

    expect(CoverCache.sanitizeId(''), isNull);
    expect(await cache.ensure('', _url), isNull);
    expect(urls, hasLength(2));
  });

  test('url non http e video locali non vengono scaricati', () async {
    final cache = cacheFor(temp);

    expect(await cache.ensure('v1', 'file:///c:/film.mp4'), isNull);
    expect(urls, isEmpty);
  });
}
