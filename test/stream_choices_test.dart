import 'package:expeditus/src/services/stream_resolver.dart';
import 'package:expeditus/src/util/stream_choices.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const renditions = [
    StreamRendition(height: 240, bitrate: 300000),
    StreamRendition(height: 360, bitrate: 800000),
    StreamRendition(height: 720, bitrate: 3000000),
  ];

  test('la rendition successiva è la più alta sotto quella corrente', () {
    expect(nextLowerRenditionHeight(renditions, 720), 360);
    expect(nextLowerRenditionHeight(renditions, 360), 240);
    expect(nextLowerRenditionHeight(renditions, 240), isNull);
  });

  test('una scelta esplicita rispettata resta quella', () {
    final adopted = adoptStreamChoices(
      _stream(activeHeight: 720, activeAudioKey: 'en-US'),
      selectedHeight: 720,
      selectedAudioKey: 'en-US',
    );

    expect(adopted.renditionHeight, 720);
    expect(adopted.audioTrackKey, 'en-US');
  });

  test('una scelta non rispettata segue quella attiva', () {
    final adopted = adoptStreamChoices(
      _stream(activeHeight: 360, activeAudioKey: 'it'),
      selectedHeight: 480,
      selectedAudioKey: 'fr',
    );

    expect(adopted.renditionHeight, 360);
    expect(adopted.audioTrackKey, 'it');
  });

  test('Auto resta Auto e una chiave assente si cancella', () {
    final adopted = adoptStreamChoices(
      _stream(activeHeight: 360),
      selectedAudioKey: 'fr',
    );

    expect(adopted.renditionHeight, isNull);
    expect(adopted.audioTrackKey, isNull);
  });
}

ResolvedStream _stream({int? activeHeight, String? activeAudioKey}) {
  return ResolvedStream(
    url: Uri.parse('https://example.com/video.m3u8'),
    quality: '360p · HLS',
    kind: 'hls',
    renditions: const [
      StreamRendition(height: 360, bitrate: 800000),
      StreamRendition(height: 720, bitrate: 3000000),
    ],
    activeRenditionHeight: activeHeight,
    activeAudioTrackKey: activeAudioKey,
  );
}
