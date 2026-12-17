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
}
