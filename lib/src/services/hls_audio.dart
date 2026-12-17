import 'dart:convert';

/// One audio rendition of an HLS master playlist.
///
/// [index] is the line it was read from, so a caller that rewrites the master
/// can point at the very same rendition instead of a guess.
class HlsAudioRendition {
  const HlsAudioRendition({
    required this.index,
    this.group,
    this.language,
    this.name,
    this.original = false,
  });

  final int index;
  final String? group;
  final String? language;
  final String? name;

  /// Whether YouTube marks this rendition as the original audio (`acont` in
  /// the rendition URI or `YT-EXT-XTAGS`), as opposed to an auto-dub.
  final bool original;

  /// Stable identity used by the player and the server: the language when
  /// present, otherwise the name.
  String get key => language ?? name ?? '';

  /// Human-readable name for a menu entry.
  String get label => name ?? language ?? '';

  /// Short code for a compact button, e.g. `IT` for `it-IT`.
  String get shortLabel {
    final primary = _primaryOf(language);
    return primary == null ? label : primary.toUpperCase();
  }
}

/// Reads the `#EXT-X-MEDIA` audio renditions of a master playlist.
List<HlsAudioRendition> parseHlsAudio(List<String> lines) {
  final renditions = <HlsAudioRendition>[];
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    if (!line.startsWith('#EXT-X-MEDIA') || !line.contains('TYPE=AUDIO')) {
      continue;
    }
    renditions.add(
      HlsAudioRendition(
        index: index,
        group: _attribute(line, 'GROUP-ID'),
        language: _attribute(line, 'LANGUAGE'),
        name: _attribute(line, 'NAME'),
        original: _isOriginal(line),
      ),
    );
  }
  return renditions;
}

/// Picks the audio rendition to play.
///
/// The explicit [trackKey] wins, then the application [language], then the
/// original track, then the first rendition of the variant's [variantGroup].
/// A key or language that the new master no longer lists falls through the
/// same rules instead of leaving an empty audio group.
HlsAudioRendition? chooseHlsAudio(
  List<HlsAudioRendition> renditions, {
  required String? variantGroup,
  String? trackKey,
  String? language,
}) {
  if (renditions.isEmpty) return null;
  final group = variantGroup == null
      ? const <HlsAudioRendition>[]
      : renditions
            .where((rendition) => _same(rendition.group, variantGroup))
            .toList();

  HlsAudioRendition? firstMatching(
    bool Function(HlsAudioRendition rendition) test,
  ) {
    for (final rendition in group) {
      if (test(rendition)) return rendition;
    }
    for (final rendition in renditions) {
      if (test(rendition)) return rendition;
    }
    return null;
  }

  final key = trackKey?.trim();
  if (key != null && key.isNotEmpty) {
    final exact = firstMatching(
      (rendition) =>
          _same(rendition.language, key) || _same(rendition.name, key),
    );
    if (exact != null) return exact;
    final primary = _primaryOf(key);
    if (primary != null) {
      final byPrimary = firstMatching(
        (rendition) => _primaryOf(rendition.language) == primary,
      );
      if (byPrimary != null) return byPrimary;
    }
  }

  final primary = _primaryOf(language);
  if (primary != null) {
    final byLanguage = firstMatching(
      (rendition) => _primaryOf(rendition.language) == primary,
    );
    if (byLanguage != null) return byLanguage;
  }

  final original = firstMatching((rendition) => rendition.original);
  if (original != null) return original;

  return group.isNotEmpty ? group.first : renditions.first;
}

String? _attribute(String line, String name) {
  return RegExp('$name="([^"]*)"').firstMatch(line)?.group(1);
}

/// Whether a rendition is the original audio.
///
/// The URI itself carries `xtags=acont=original` (URL-encoded) in the `sgoap`
/// path segment, which is sometimes the only marker YouTube puts in the
/// manifest; `YT-EXT-XTAGS` is the same metadata in base64. YouTube also names
/// the rendition `... - original`, the only marker some masters carry.
bool _isOriginal(String line) {
  if ((_attribute(line, 'NAME') ?? '').toLowerCase().contains('original')) {
    return true;
  }
  final tags = _attribute(line, 'YT-EXT-XTAGS');
  if (tags != null) {
    try {
      if (utf8.decode(base64.decode(tags)).contains('original')) return true;
    } on Object {
      // A malformed tag is not a reason to stop.
    }
  }
  final uri = _attribute(line, 'URI');
  if (uri != null) {
    try {
      if (RegExp(r'xtags=acont=original').hasMatch(Uri.decodeComponent(uri))) {
        return true;
      }
    } on Object {
      // Fall through: no marker, no claim.
    }
  }
  return false;
}

/// Primary language subtag of [code], lowercased, e.g. `it` for `it-IT`.
String? _primaryOf(String? code) {
  final value = code?.trim().toLowerCase().replaceAll('_', '-');
  if (value == null || value.isEmpty) return null;
  final primary = value.split('-').first;
  return primary.isEmpty ? null : primary;
}

bool _same(String? a, String? b) {
  final left = a?.trim().toLowerCase();
  final right = b?.trim().toLowerCase();
  return left != null && left.isNotEmpty && left == right;
}
