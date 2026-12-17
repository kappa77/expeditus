import '../services/stream_resolver.dart';

/// Highest rendition height strictly below [current], or null when none is
/// lower.
///
/// An explicit choice that the new master no longer offers steps to this
/// height instead of keeping a label the player cannot honour.
int? nextLowerRenditionHeight(
  Iterable<StreamRendition> renditions,
  int current,
) {
  int? lower;
  for (final rendition in renditions) {
    if (rendition.height >= current) continue;
    if (lower == null || rendition.height > lower) lower = rendition.height;
  }
  return lower;
}
