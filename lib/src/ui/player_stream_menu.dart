import 'package:flutter/material.dart';

import '../services/stream_resolver.dart';
import '../theme.dart';
import '../util/l10n.dart';

/// App-bar button that shows the current video rendition and lets the viewer
/// pick another height, or go back to the automatic choice.
class PlayerQualityButton extends StatelessWidget {
  const PlayerQualityButton({
    super.key,
    required this.renditions,
    required this.selectedHeight,
    required this.busy,
    this.enabled = true,
    required this.onSelected,
  });

  final List<StreamRendition> renditions;

  /// Explicitly selected height; null means the automatic choice.
  final int? selectedHeight;
  final bool busy;
  final bool enabled;

  /// `null` selects the automatic, measured-bandwidth rendition.
  final ValueChanged<int?> onSelected;

  @override
  Widget build(BuildContext context) {
    if (renditions.length < 2) return const SizedBox.shrink();
    final l10n = context.l10n;
    final label = selectedHeight == null
        ? l10n.qualityAuto
        : '${selectedHeight}p';
    return PopupMenuButton<int>(
      key: const Key('quality-button'),
      tooltip: l10n.videoQuality,
      enabled: enabled && !busy,
      onSelected: (value) => onSelected(value == 0 ? null : value),
      itemBuilder: (context) => [
        _checkableItem(0, l10n.qualityAuto, selectedHeight == null),
        for (final rendition in renditions)
          _checkableItem(
            rendition.height,
            '${rendition.height}p',
            rendition.height == selectedHeight,
          ),
      ],
      child: _MenuButtonLabel(
        icon: Icons.high_quality_rounded,
        label: label,
        busy: busy,
      ),
    );
  }

  static PopupMenuItem<int> _checkableItem(
    int value,
    String label,
    bool checked,
  ) {
    return PopupMenuItem<int>(
      value: value,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [_checkSlot(checked), const SizedBox(width: 8), Text(label)],
      ),
    );
  }
}

/// App-bar button that shows the active audio track and lets the viewer pick
/// another one.
class PlayerAudioButton extends StatelessWidget {
  const PlayerAudioButton({
    super.key,
    required this.tracks,
    required this.activeKey,
    required this.busy,
    this.enabled = true,
    required this.onSelected,
  });

  final List<StreamAudioTrack> tracks;

  /// Key of the active track; the first track is shown when it is missing.
  final String? activeKey;
  final bool busy;
  final bool enabled;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    if (tracks.length < 2) return const SizedBox.shrink();
    final l10n = context.l10n;
    StreamAudioTrack? active;
    for (final track in tracks) {
      if (track.key == activeKey) {
        active = track;
        break;
      }
    }
    active ??= tracks.first;
    return PopupMenuButton<String>(
      key: const Key('audio-track-button'),
      tooltip: l10n.audioTrack,
      enabled: enabled && !busy,
      onSelected: onSelected,
      itemBuilder: (context) => [
        for (final track in tracks)
          PopupMenuItem<String>(
            value: track.key,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _checkSlot(track.key == activeKey),
                const SizedBox(width: 8),
                Flexible(child: Text(track.label)),
                if (track.original) ...[
                  const SizedBox(width: 6),
                  Text(
                    l10n.audioOriginal,
                    style: const TextStyle(
                      fontSize: 11,
                      color: ExpeditusColors.muted,
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
      child: _MenuButtonLabel(
        icon: Icons.audiotrack_rounded,
        label: active.shortLabel,
        busy: busy,
      ),
    );
  }
}

Widget _checkSlot(bool checked) {
  return SizedBox(
    width: 22,
    child: checked
        ? const Icon(Icons.check_rounded, size: 18)
        : const SizedBox.shrink(),
  );
}

class _MenuButtonLabel extends StatelessWidget {
  const _MenuButtonLabel({
    required this.icon,
    required this.label,
    required this.busy,
  });

  final IconData icon;
  final String label;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17),
          const SizedBox(width: 4),
          if (busy)
            const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Text(label, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}
