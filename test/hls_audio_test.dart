import 'dart:convert';

import 'package:expeditus/src/services/hls_audio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('legge indice, gruppo, lingua e nome delle tracce audio', () {
    final tracks = parseHlsAudio(const [
      '#EXTM3U',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES',
      '#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO="234"',
      'video.m3u8',
    ]);

    expect(tracks, hasLength(1));
    final track = tracks.single;
    expect(track.index, 1);
    expect(track.group, '234');
    expect(track.language, 'en-US');
    expect(track.name, 'American English - dubbed-auto');
    expect(track.original, isFalse);
    expect(track.key, 'en-US');
    expect(track.shortLabel, 'EN');
  });

  test('riconosce l’originale dal tag base64 e dal URI', () {
    final tags = base64.encode(utf8.encode('acont=original'));
    final tracks = parseHlsAudio([
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="Default",'
          'YT-EXT-XTAGS="$tags"',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",NAME="Altro",'
          'URI="orig.m3u8?sgoap=xtags%3Dacont%3Doriginal"',
    ]);

    expect(tracks[0].original, isTrue);
    expect(tracks[1].original, isTrue);
  });

  test('la chiave richiesta vince sulla lingua e sull’originale', () {
    final tracks = parseHlsAudio(const [
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="English original"',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",NAME="Italiano"',
    ]);

    final chosen = chooseHlsAudio(
      tracks,
      variantGroup: '234',
      trackKey: 'en-US',
      language: 'it',
    );

    expect(chosen?.language, 'en-US');
    expect(
      chooseHlsAudio(
        tracks,
        variantGroup: '234',
        trackKey: 'fr',
        language: 'it',
      )?.language,
      'it',
    );
  });

  test('senza chiave segue lingua, originale e primo del gruppo', () {
    final tracks = parseHlsAudio(const [
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",LANGUAGE="en-US",'
          'NAME="English original"',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",NAME="Italiano"',
    ]);

    expect(
      chooseHlsAudio(tracks, variantGroup: '234', language: 'it')?.language,
      'it',
    );
    expect(
      chooseHlsAudio(tracks, variantGroup: '233', language: 'de')?.language,
      'en-US',
    );
  });
}
