import 'dart:io';

import 'package:flutter/material.dart';

import '../models.dart';
import '../services/cover_cache.dart';
import '../theme.dart';

/// The cover of [video], resolved through [CoverCache].
///
/// Fills its parent: the caller gives it the size (a `SizedBox` plus an
/// `AspectRatio` in list rows, an `AspectRatio` in the cast overlay). While the
/// cache has no file — first run, offline, deleted video — it shows a muted
/// placeholder instead of fetching from the network itself, so widget tests and
/// goldens never depend on the network.
class VideoCover extends StatefulWidget {
  const VideoCover({
    super.key,
    required this.cache,
    required this.video,
    this.radius = 6,
    this.fit = BoxFit.cover,
    this.placeholderIconSize = 18,
  });

  final CoverCache cache;
  final VideoItem video;
  final double radius;
  final BoxFit fit;
  final double placeholderIconSize;

  @override
  State<VideoCover> createState() => _VideoCoverState();
}

class _VideoCoverState extends State<VideoCover> {
  File? _file;

  /// Drops the result of a load that the next one superseded.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(VideoCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.video.id != widget.video.id ||
        oldWidget.cache != widget.cache) {
      _load();
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final video = widget.video;
    File? file;
    try {
      file = await widget.cache.local(video.id);
      if (file == null && !video.isLocal) {
        file = await widget.cache.ensure(video.id, video.thumbnailUrl);
      }
    } on Object {
      file = null;
    }
    if (!mounted || generation != _generation) return;
    setState(() => _file = file);
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: SizedBox.expand(
        child: file == null
            ? _placeholder()
            : Image.file(
                file,
                fit: widget.fit,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => _placeholder(),
              ),
      ),
    );
  }

  Widget _placeholder() {
    return Container(
      decoration: BoxDecoration(
        color: ExpeditusColors.surfaceAlt,
        border: Border.all(color: ExpeditusColors.border),
      ),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          size: widget.placeholderIconSize,
          color: ExpeditusColors.muted.withValues(alpha: 0.7),
        ),
      ),
    );
  }
}
