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

/// The explicit choices a newly resolved stream leaves in force.
class AdoptedStreamChoices {
  const AdoptedStreamChoices({this.renditionHeight, this.audioTrackKey});

  final int? renditionHeight;
  final String? audioTrackKey;
}

/// Keeps an explicit height or audio key only when the resolved stream honours
/// it; otherwise the choice follows the active value (or is cleared when the
/// stream offers none). `null` input stays `null`, so `Auto` remains `Auto`.
AdoptedStreamChoices adoptStreamChoices(
  ResolvedStream stream, {
  int? selectedHeight,
  String? selectedAudioKey,
}) {
  final height =
      selectedHeight != null && selectedHeight != stream.activeRenditionHeight
      ? stream.activeRenditionHeight
      : selectedHeight;
  final key =
      selectedAudioKey != null && selectedAudioKey != stream.activeAudioTrackKey
      ? stream.activeAudioTrackKey
      : selectedAudioKey;
  return AdoptedStreamChoices(renditionHeight: height, audioTrackKey: key);
}
