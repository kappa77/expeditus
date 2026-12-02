import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Disk-backed cache for video cover images.
///
/// A cover is fetched once and then served from
/// `<application support>/covers/<id>.jpg`, so lists keep their covers across
/// restarts and stay readable offline. Every failure (unreachable network,
/// missing directory, hostile id) resolves to `null` instead of throwing: a
/// cover is decoration, never a reason for a row not to render.
class CoverCache {
  CoverCache({
    http.Client? client,
    Future<Directory> Function()? directoryProvider,
    this.maxEntries = 200,
    this.timeout = const Duration(seconds: 10),
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _directoryProvider = directoryProvider ?? _defaultDirectory;

  /// Files kept on disk before the oldest covers are removed.
  final int maxEntries;

  /// Upper bound for a single download.
  final Duration timeout;

  final http.Client _client;
  final bool _ownsClient;
  final Future<Directory> Function() _directoryProvider;

  /// One download per id, shared by every caller that asks while it runs.
  final Map<String, Future<File?>> _inFlight = {};

  /// Ids that failed in this session; a deleted or private video is not
  /// retried on every scroll.
  final Set<String> _failed = {};

  static final RegExp _invalidCharacters = RegExp(r'[^A-Za-z0-9_-]');

  static Future<Directory> _defaultDirectory() async {
    final base = await getApplicationSupportDirectory();
    return Directory(p.join(base.path, 'covers'));
  }

  /// Maps an id to a file name that cannot escape the cache directory.
  static String? sanitizeId(String id) {
    final sanitized = id.replaceAll(_invalidCharacters, '_');
    final trimmed = sanitized.length > 80
        ? sanitized.substring(0, 80)
        : sanitized;
    return trimmed.isEmpty ? null : trimmed;
  }

  /// The cached cover for [id], or `null` when it has not been downloaded.
  Future<File?> local(String id) async {
    final name = sanitizeId(id);
    if (name == null) return null;
    try {
      final directory = await _directoryProvider();
      final file = File(p.join(directory.path, '$name.jpg'));
      if (await file.exists() && await file.length() > 0) return file;
    } on Object {
      // No directory, no permission: simply no cover.
    }
    return null;
  }

  /// The cached cover for [id], downloading it from [url] once when missing.
  Future<File?> ensure(String id, String url) {
    final name = sanitizeId(id);
    if (name == null) return Future.value(null);
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return Future.value(null);
    }
    final running = _inFlight[name];
    if (running != null) return running;
    final future = _fetch(name, uri);
    _inFlight[name] = future;
    return future.whenComplete(() => _inFlight.remove(name));
  }

  Future<File?> _fetch(String name, Uri uri) async {
    if (_failed.contains(name)) return null;
    final cached = await local(name);
    if (cached != null) return cached;

    File? temporary;
    try {
      final response = await _client.get(uri).timeout(timeout);
      final contentType = response.headers['content-type'] ?? '';
      // A captive portal answers 200 with HTML: saving that as a cover would
      // leave a file that never decodes and is never downloaded again.
      final notAnImage =
          contentType.isNotEmpty && !contentType.startsWith('image/');
      if (response.statusCode != 200 ||
          response.bodyBytes.isEmpty ||
          notAnImage) {
        _failed.add(name);
        return null;
      }
      final directory = await _directoryProvider();
      if (!await directory.exists()) {
        await directory.create(recursive: true);
      }
      final file = File(p.join(directory.path, '$name.jpg'));
      temporary = File('${file.path}.tmp');
      await temporary.writeAsBytes(response.bodyBytes, flush: true);
      await temporary.rename(file.path);
      temporary = null;
      await _evict(directory);
      return file;
    } on Object {
      _failed.add(name);
      return null;
    } finally {
      if (temporary != null) {
        try {
          if (await temporary.exists()) await temporary.delete();
        } on Object {
          // A leftover temp file is harmless; eviction ignores it.
        }
      }
    }
  }

  /// Keeps the directory at [maxEntries] covers, dropping the oldest first.
  Future<void> _evict(Directory directory) async {
    try {
      final files = <File>[];
      await for (final entity in directory.list()) {
        if (entity is File && entity.path.endsWith('.jpg')) {
          files.add(entity);
        }
      }
      if (files.length <= maxEntries) return;
      final dated = <(File, DateTime)>[];
      for (final file in files) {
        try {
          dated.add((file, (await file.stat()).modified));
        } on Object {
          // A file that vanished mid-scan needs no eviction.
        }
      }
      dated.sort((a, b) => a.$2.compareTo(b.$2));
      final excess = files.length - maxEntries;
      for (var i = 0; i < excess && i < dated.length; i++) {
        try {
          await dated[i].$1.delete();
        } on Object {
          // A file that is already gone is already evicted.
        }
      }
    } on Object {
      // Eviction is housekeeping: never fail a download over it.
    }
  }

  /// Releases the client when this cache created it.
  Future<void> close() async {
    if (_ownsClient) _client.close();
  }
}
