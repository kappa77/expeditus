# Per-video rendition and audio track picker — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let the viewer see and switch the available video renditions and audio tracks of the current video from two small buttons in the player.

**Architecture:** The resolver keeps the rendition and audio-rendition lists it already finds in the HLS master and reports them on `ResolvedStream`. The player stores an explicit height and audio key, resolves again with them, publishes a master reduced to that choice through `MediaServer`, and reopens at the current position. The choice lives with the player page, survives recovery, and is not persisted.

**Tech Stack:** Flutter, Dart, media_kit/libmpv, HLS master rewriting in the local `MediaServer`, `flutter_localizations` ARB files.

**Spec:** `docs/superpowers/specs/2026-12-16-player-renditions-audio-tracks-design.md`

## Global Constraints

- Video choices are H.264 only. VP9/AV1 over HLS is fragmented MP4 with `EXT-X-MAP` and the local segment server does not serve it reliably.
- The automatic choice stays `Auto`: measured bandwidth under the existing 360p ceiling. An explicit height may exceed the ceiling and skips the bandwidth probe.
- The choice is per video, lives with `PlayerPage`, and is not written to the database. A new video starts from `Auto` and the application language.
- The two buttons are hidden for local files, while casting, and when fewer than two options exist.
- No new packages. Four locales (`it`, `en`, `de`, `es`) for every new string.
- Existing test names are Italian; follow the file style. Format with `dart format`.

## Review Focus

- A requested height missing from the new master must land on the closest lower rendition and the button must follow, never claim the missing height.
- A selected audio key missing from the new master must fall back to the language/original rules and never leave an empty audio group.
- Reopening while paused must stay paused at the same position; reopening while playing must resume.
- Local files and active casts never show the two buttons.
- Duplicate languages across audio groups must produce one menu entry per key; the server may retarget the variant's `AUDIO` group.

---

### Task 1: Shared HLS audio rendition parser and chooser

**Files:**
- Create: `lib/src/services/hls_audio.dart`
- Test: `test/hls_audio_test.dart`

**Interfaces:**
- Produces:
  - `class HlsAudioRendition { const HlsAudioRendition({required int index, String? group, String? language, String? name, bool original = false}); int get index; String? get group; String? get language; String? get name; bool get original; String get key; String get label; String get shortLabel; }`
  - `List<HlsAudioRendition> parseHlsAudio(List<String> lines)`
  - `HlsAudioRendition? chooseHlsAudio(List<HlsAudioRendition> renditions, {required String? variantGroup, String? trackKey, String? language})`

- [ ] **Step 1: Write the failing tests**

Create `test/hls_audio_test.dart`:

```dart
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
      chooseHlsAudio(tracks, variantGroup: '234', trackKey: 'fr', language: 'it')
          ?.language,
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
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/hls_audio_test.dart`
Expected: FAIL — `Error: Couldn't resolve the package 'expeditus/src/services/hls_audio.dart'` / undefined `parseHlsAudio`.

- [ ] **Step 3: Implement the parser and chooser**

Create `lib/src/services/hls_audio.dart` with the classes and functions above. Port the parsing logic from `MediaServer._audioInfo` (`GROUP-ID`, `LANGUAGE`, `NAME`, `YT-EXT-XTAGS` base64, `URI` with `xtags=acont=original`, URL-decoded inside `on Object` guards). `key` is `language ?? name ?? ''`; `label` is `name ?? language ?? ''`; `shortLabel` is the primary subtag of `language` uppercased (`it` → `IT`, `en-US` → `EN`), otherwise `label`.

`chooseHlsAudio` selects in this order, always with case-insensitive comparisons:
1. `trackKey` equal to `language` or `name`, first inside `variantGroup`, then everywhere; then the same by primary language (`it` matches `it-IT`).
2. `language` primary subtag, inside the group then everywhere.
3. `original`, inside the group then everywhere.
4. first of the group, else the first rendition.

Return `null` only when `renditions` is empty.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/hls_audio_test.dart`
Expected: PASS (4 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/src/services/hls_audio.dart test/hls_audio_test.dart
git commit -m "Read HLS audio renditions from the master"
```

---

### Task 2: `VisionOsHls` reports the rendition and audio lists

**Files:**
- Modify: `lib/src/services/stream_resolver.dart` (model only)
- Modify: `lib/src/services/visionos_hls.dart`
- Test: `test/visionos_hls_test.dart`

**Interfaces:**
- Consumes: `hls_audio.dart` (`parseHlsAudio`, `chooseHlsAudio`).
- Produces:
  - `ResolvedStream` fields used here: `renditions` (`List<StreamRendition>`), `audioTracks` (`List<StreamAudioTrack>`), `activeRenditionHeight` (`int?`), `activeAudioTrackKey` (`String?`). Add them in `stream_resolver.dart` in this task:
    - `class StreamRendition { const StreamRendition({required int height, required int bitrate}); final int height; final int bitrate; }`
    - `class StreamAudioTrack { const StreamAudioTrack({required String key, required String label, String? language, bool original = false}); final String key; final String label; final String? language; final bool original; String get shortLabel; }`
    - `ResolvedStream` named parameters `this.renditions = const [], this.audioTracks = const [], this.activeRenditionHeight, this.activeAudioTrackKey`. Task 3 fills them from the progressive manifest.
  - `VisionOsHls.resolve(String videoId, {String? languageCode, int? maxHeight, int? renditionHeight, String? audioTrackKey})`

- [ ] **Step 1: Add the failing tests**

Append to `test/visionos_hls_test.dart`:

```dart
  test('elenca le rendition e segna quella attiva', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', maxHeight: 360);

    expect(stream!.renditions.map((r) => r.height), [240, 360, 720, 1080]);
    expect(stream.activeRenditionHeight, 360);
    expect(stream.quality, '360p · HLS');
  });

  test('la rendition richiesta supera il tetto e non misura la banda', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve(
      'video',
      maxHeight: 360,
      renditionHeight: 720,
    );

    expect(stream!.quality, '720p · HLS');
    expect(stream.hlsMaxBitrate, 3801024);
    expect(stream.activeRenditionHeight, 720);
    expect(
      network.requested.where((path) => path.startsWith('/v')),
      isEmpty,
    );
  });

  test('a parità di altezza la rendition esplicita preferisce H.264', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="140",NAME="Italiano"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=805244,RESOLUTION=640x360,'
          'CODECS="avc1.4D401E,mp4a.40.2",AUDIO="140"\n'
          'v360avc.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=924735,RESOLUTION=640x360,'
          'CODECS="vp09.00.21.08,mp4a.40.2",AUDIO="140"\n'
          'v360vp9.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', renditionHeight: 360);

    expect(stream!.hlsMaxBitrate, 805244);
    expect(stream.activeRenditionHeight, 360);
  });

  test('un’altezza assente scende alla rendition più vicina sotto', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', renditionHeight: 480);

    expect(stream!.activeRenditionHeight, 360);
    expect(stream.quality, '360p · HLS');
  });

  test('elenca le tracce audio e sceglie quella richiesta', () async {
    final network = _FakeNetwork(
      masterDelay: const Duration(milliseconds: 30),
      playlistDelay: const Duration(milliseconds: 30),
      master:
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
          'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="orig.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="235",LANGUAGE="it",'
          'NAME="Italiano - doppiaggio",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub-it.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
          'AUDIO="234"\n'
          'v720.m3u8\n',
    );
    final hls = VisionOsHls(
      client: network.client(),
      clock: () => network.now,
      speedCache: NetworkSpeedCache(),
    );
    addTearDown(hls.close);

    final stream = await hls.resolve('video', audioTrackKey: 'en-US');

    // The duplicate Italian rendition in group 235 is one menu entry.
    expect(stream!.audioTracks.map((track) => track.key), ['en-US', 'it']);
    expect(stream.activeAudioTrackKey, 'en-US');
    expect(stream.audioTracks.last.original, isTrue);
  });
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/visionos_hls_test.dart`
Expected: FAIL — `renditions` / `audioTracks` / `activeRenditionHeight` are not defined, or `resolve` has no `renditionHeight` parameter.

- [ ] **Step 3: Implement the lists and the explicit selection**

In `visionos_hls.dart`:
- Add `renditionHeight` and `audioTrackKey` to `resolve` and pass them to the master choice.
- Fetch the master once, split it into `lines`, parse variants from those lines, and parse audio with `parseHlsAudio(lines)`.
- Build `renditions` from the variant pool: prefer `codecRank == 3` (avc1) when any exist, one entry per height using the highest bandwidth, ascending. Add `audioGroup` to `_Variant` from `AUDIO="..."`.
- Explicit height: pick the highest-bandwidth avc1 at exactly that height; when the height is absent, use the closest lower height, else the closest available (lowest); skip `_measure` and its playlist request.
- Automatic path: unchanged measurement, ceiling and `_choose`.
- Build `audioTracks` from the parsed renditions, deduplicated by `key`, skipping empty keys. Choose the active rendition with `chooseHlsAudio(..., variantGroup: chosen.audioGroup, trackKey: audioTrackKey, language: language)` and report its `key`.
- Keep the unreadable-master fallbacks (`bitsPerSecond = fallbackBitsPerSecond`, empty lists) and the not-a-master fallback (`bitsPerSecond = null`, empty lists).

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/visionos_hls_test.dart`
Expected: PASS (all existing tests plus the 5 new ones).

- [ ] **Step 5: Commit**

```bash
git add lib/src/services/stream_resolver.dart lib/src/services/visionos_hls.dart test/visionos_hls_test.dart
git commit -m "List HLS renditions and audio tracks in the resolver"
```

---

### Task 3: Resolver overrides and progressive lists

**Files:**
- Modify: `lib/src/services/stream_resolver.dart`
- Test: `test/stream_resolver_test.dart`

**Interfaces:**
- Consumes: `VisionOsHls.resolve` from Task 2.
- Produces:
  - `StreamResolver.resolveVideo(String videoId, {int? maxHeight, bool preferMuxed = false, int? maxBytes, int? renditionHeight, String? audioTrackKey})`
  - `StreamResolver.selectStream(StreamManifest manifest, {int? maxHeight, bool preferMuxed = false, String? preferredLanguage, int? maxBytes, int? renditionHeight, String? audioTrackKey})`
  - `StreamResolver._selectAudio(..., {required String? preferredLanguage, String? trackKey})` behavior: an exact `trackKey` match scores 1000 and wins over the original/default bonuses.

- [ ] **Step 1: Add the failing tests**

Append to `test/stream_resolver_test.dart`:

```dart
  test('la rendition richiesta sceglie l’altezza esatta', () {
    final stream = StreamResolver.selectStream(
      StreamManifest([_hls(360), _hls(720), _hls(1080)]),
      maxHeight: 360,
      renditionHeight: 720,
    );

    expect(stream.quality, '720p · HLS');
    expect(stream.url.path, '/720.m3u8');
    expect(stream.activeRenditionHeight, 720);
  });

  test('elenca le rendition progressive una volta per altezza', () {
    final stream = StreamResolver.selectStream(
      StreamManifest([
        _videoOnly(1080, bitrate: 3000000),
        _videoOnly(1080, codec: 'av01.0.08M.08', bitrate: 2000000),
        _videoOnly(720, codec: 'avc1.640028'),
        _audio('it.4', 'Italian original', isDefault: true),
      ]),
    );

    expect(stream.renditions.map((r) => r.height), [720, 1080]);
    expect(stream.renditions.last.bitrate, 3000000);
    expect(stream.activeRenditionHeight, 1080);
  });

  test('la traccia audio richiesta vince sull’originale', () {
    final stream = StreamResolver.selectStream(
      StreamManifest([
        _videoOnly(1080),
        _audio('en-US.10', 'English original', isDefault: true),
        _audio('it.4', 'Italian', isDefault: false),
      ]),
      audioTrackKey: 'it',
    );

    expect(stream.audioUrl?.path, contains('audio-it.4-140.m4a'));
    expect(stream.activeAudioTrackKey, 'it');
    expect(stream.audioTracks.map((track) => track.key), ['en-US', 'it']);
  });

  test('un muxed non espone tracce audio separate', () {
    final stream = StreamResolver.selectStream(StreamManifest([_muxed(360)]));

    expect(stream.renditions.map((r) => r.height), [360]);
    expect(stream.activeRenditionHeight, 360);
    expect(stream.audioTracks, isEmpty);
  });
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/stream_resolver_test.dart`
Expected: FAIL — `renditionHeight`, `audioTrackKey`, `activeRenditionHeight`, `renditions` and `audioTracks` are undefined.

- [ ] **Step 3: Implement the overrides and the lists**

In `stream_resolver.dart`:
- Add the `StreamRendition` / `StreamAudioTrack` classes if Task 2 did not, with `shortLabel` = primary language uppercased, else `label`.
- Thread `renditionHeight` and `audioTrackKey` through `resolveVideo`, `_tryHls`, `_resolveAndroidFast`, `_attempt` and `selectStream`.
- Use `final effectiveMaxHeight = renditionHeight ?? maxHeight;` everywhere the old `maxHeight` limited the choice (budget fitting, hls-muxed eligibility, `_selectVideo`, split stream).
- `_selectAudio` gains `trackKey`; an exact match on the id prefix or display name (case-insensitive) adds 1000 to the score, so the explicit pick wins over `original` and `isDefault`.
- Add `_renditionsFor(StreamManifest)`: collect heights/bitrates from `manifest.hls`, `manifest.muxed`, `manifest.videoOnly`; keep H.264 candidates at a height when any exist, otherwise the highest bitrate at that height; one entry per height, ascending.
- Every `ResolvedStream` returned by `selectStream` carries `renditions` and `activeRenditionHeight` for the chosen stream. In the split-stream and audio-only branches also carry `audioTracks` (keys from `_audioKey`) and `activeAudioTrackKey`. Muxed/HLS-muxed branches carry `audioTracks: const []`.
- `_BudgetChoice` gains `height`; its `ResolvedStream` reports it.
- `_largestFitting` accepts `effectiveMaxHeight` and the explicit `trackKey`, and forwards it to `_selectAudio` so the budget path does not lose the chosen track.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/stream_resolver_test.dart test/visionos_hls_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/src/services/stream_resolver.dart test/stream_resolver_test.dart
git commit -m "Carry rendition and audio overrides through the resolver"
```

---

### Task 4: `MediaServer` accepts the audio rendition per publication

**Files:**
- Modify: `lib/src/services/dlna/media_server.dart`
- Modify: `test/cast_controller_test.dart` (fake server signature)
- Modify: `test/cast_dialog_test.dart` (fake server signature)
- Test: `test/media_server_test.dart`

**Interfaces:**
- Consumes: `hls_audio.dart` from Task 1.
- Produces:
  - `CastMediaServer.publishRemote(Uri source, {required String contentType, bool playlist = false, bool loopback = false, int? maxVariantBitrate, String? audioTrack})`
  - `MediaServer.publishRemote(...)` with the same optional `audioTrack`.
  - `_MediaEntry.audioTrack`; the rewrite uses `entry.audioTrack ?? preferredAudioLanguage`.

- [ ] **Step 1: Add the failing tests**

Append to `test/media_server_test.dart`:

```dart
  test('la traccia audio della pubblicazione vince sulla lingua del server',
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requested = <String>[];
    upstream.listen((request) async {
      requested.add(request.uri.path);
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      if (request.uri.path == '/master.m3u8') {
        response.write(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="233",LANGUAGE="en-US",'
          'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="dub.m3u8"\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
          'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES,'
          'URI="orig.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=3801024,RESOLUTION=1280x720,'
          'AUDIO="234"\n'
          'video.m3u8\n',
        );
      } else {
        response.write('#EXTM3U\n#EXT-X-ENDLIST\n');
      }
      await response.close();
    });

    final server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
      preferredAudioLanguage: 'it',
    );
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      maxVariantBitrate: 4000000,
      audioTrack: 'en-US',
    );

    final text = String.fromCharCodes((await _get(local)).body);
    final audio = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audio, hasLength(1));
    expect(audio.single, contains('LANGUAGE="en-US"'));
    expect(audio.single, contains('DEFAULT=YES'));
    // The variant follows the selected track's group, not its original one.
    expect(text, contains('AUDIO="233"'));
    expect(text, isNot(contains('AUDIO="234"')));

    final audioUri = RegExp(r'URI="([^"]*)"').firstMatch(audio.single)!.group(1)!;
    await _get(Uri.parse(audioUri));
    expect(requested, contains('/dub.m3u8'));
    expect(requested, isNot(contains('/orig.m3u8')));
  });

  test('senza tetto di banda la traccia scelta diventa la predefinita',
      () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    upstream.listen((request) async {
      final response = request.response;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/vnd.apple.mpegurl',
      );
      response.write(
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="en-US",'
        'NAME="American English - dubbed-auto",DEFAULT=NO,AUTOSELECT=YES\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="234",LANGUAGE="it",'
        'NAME="Italiano - original",DEFAULT=NO,AUTOSELECT=YES\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,AUDIO="234"\n'
        'child.m3u8\n',
      );
      await response.close();
    });

    final server = MediaServer(
      addressProvider: () async => InternetAddress.loopbackIPv4,
      preferredAudioLanguage: 'it',
    );
    addTearDown(server.close);
    final local = await server.publishRemote(
      Uri.parse('http://127.0.0.1:${upstream.port}/master.m3u8'),
      contentType: 'application/vnd.apple.mpegurl',
      playlist: true,
      audioTrack: 'en-US',
    );

    final text = String.fromCharCodes((await _get(local)).body);
    final audio = text
        .split('\n')
        .where((line) => line.startsWith('#EXT-X-MEDIA'))
        .toList();
    expect(audio, hasLength(2));
    expect(audio[0], contains('LANGUAGE="en-US"'));
    expect(audio[0], contains('DEFAULT=YES'));
    expect(audio[1], contains('LANGUAGE="it"'));
    expect(audio[1], contains('DEFAULT=NO'));
  });
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/media_server_test.dart`
Expected: FAIL — `publishRemote` has no `audioTrack` named parameter.

- [ ] **Step 3: Implement the per-publication audio choice**

- Add `String? audioTrack` to the abstract and concrete `publishRemote`, `_registerRemote` and `_MediaEntry`.
- Add `String? audioTrack` to `_fake` servers in `test/cast_controller_test.dart` and `test/cast_dialog_test.dart` (same optional named parameter, ignored).
- Replace `_audioLines`, `_audioInfo`, `_AudioInfo` and `_preferredAudioLine` in `media_server.dart` with `parseHlsAudio` + `chooseHlsAudio`. `_preferOriginalAudio` and `_masterPlan` take the per-entry key and fall back to `preferredAudioLanguage`.
- `_handle` passes `entry.audioTrack` to both `_preferOriginalAudio` and `_rewritePlaylist`.

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/media_server_test.dart test/cast_controller_test.dart test/cast_dialog_test.dart`
Expected: PASS, including the pre-existing audio tests.

- [ ] **Step 5: Commit**

```bash
git add lib/src/services/dlna/media_server.dart test/media_server_test.dart test/cast_controller_test.dart test/cast_dialog_test.dart
git commit -m "Choose the HLS audio rendition per publication"
```

---

### Task 5: Localization and the two buttons

**Files:**
- Modify: `lib/l10n/app_it.arb`, `lib/l10n/app_en.arb`, `lib/l10n/app_de.arb`, `lib/l10n/app_es.arb`
- Regenerate: `lib/l10n/generated/*` with `flutter gen-l10n`
- Create: `lib/src/ui/player_stream_menu.dart`
- Create: `lib/src/util/stream_choices.dart`
- Modify: `test/localization_test.dart`
- Test: `test/player_stream_menu_test.dart`
- Test: `test/stream_choices_test.dart`

**Interfaces:**
- Consumes: `StreamRendition` / `StreamAudioTrack` from Task 3.
- Produces:
  - `int? nextLowerRenditionHeight(Iterable<StreamRendition> renditions, int current)` — the highest height strictly below `current`, or `null`.
  - `class PlayerQualityButton extends StatelessWidget` with `renditions`, `selectedHeight`, `busy`, `enabled`, `onSelected` (`ValueChanged<int?>`), hidden when `renditions.length < 2`.
  - `class PlayerAudioButton extends StatelessWidget` with `tracks`, `activeKey`, `busy`, `enabled`, `onSelected` (`ValueChanged<String>`), hidden when `tracks.length < 2`.
  - Keys `quality-button` and `audio-track-button` on the popup buttons.

- [ ] **Step 1: Write the failing tests**

In `test/localization_test.dart`, after the existing volume expectations, add:

```dart
    expect(it.videoQuality, 'Qualità video');
    expect(en.videoQuality, 'Video quality');
    expect(de.videoQuality, 'Videoqualität');
    expect(es.videoQuality, 'Calidad de vídeo');
    expect(it.audioTrack, 'Traccia audio');
    expect(it.qualityAuto, 'Automatica');
    expect(it.audioOriginal, 'Originale');
```

Create `test/stream_choices_test.dart`:

```dart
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
```

Create `test/player_stream_menu_test.dart`:

```dart
import 'package:expeditus/l10n/generated/app_localizations.dart';
import 'package:expeditus/src/services/stream_resolver.dart';
import 'package:expeditus/src/ui/player_stream_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _harness(Widget child) => MaterialApp(
  locale: const Locale('it'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: Scaffold(appBar: AppBar(actions: [child])),
);

void main() {
  testWidgets('la qualità mostra Auto e le altezze e riporta la scelta', (
    tester,
  ) async {
    int? selected;
    await tester.pumpWidget(
      _harness(
        PlayerQualityButton(
          renditions: const [
            StreamRendition(height: 240, bitrate: 300000),
            StreamRendition(height: 360, bitrate: 800000),
            StreamRendition(height: 720, bitrate: 3000000),
          ],
          selectedHeight: 360,
          busy: false,
          onSelected: (value) => selected = value,
        ),
      ),
    );

    expect(find.text('360p'), findsOneWidget);
    await tester.tap(find.byKey(const Key('quality-button')));
    await tester.pumpAndSettle();
    expect(find.text('Automatica'), findsOneWidget);
    await tester.tap(find.text('720p').last);
    await tester.pumpAndSettle();

    expect(selected, 720);
  });

  testWidgets('l’audio elenca le tracce, segna l’attiva e riporta la scelta', (
    tester,
  ) async {
    String? selected;
    await tester.pumpWidget(
      _harness(
        PlayerAudioButton(
          tracks: const [
            StreamAudioTrack(
              key: 'it',
              label: 'Italiano - original',
              language: 'it',
              original: true,
            ),
            StreamAudioTrack(
              key: 'en-US',
              label: 'American English - dubbed-auto',
              language: 'en-US',
            ),
          ],
          activeKey: 'it',
          busy: false,
          onSelected: (value) => selected = value,
        ),
      ),
    );

    expect(find.text('IT'), findsOneWidget);
    await tester.tap(find.byKey(const Key('audio-track-button')));
    await tester.pumpAndSettle();
    expect(find.text('Italiano - original'), findsOneWidget);
    expect(find.text('American English - dubbed-auto'), findsOneWidget);
    expect(find.text('Originale'), findsOneWidget);
    await tester.tap(find.text('American English - dubbed-auto'));
    await tester.pumpAndSettle();

    expect(selected, 'en-US');
  });

  testWidgets('con una sola opzione i pulsanti restano nascosti', (
    tester,
  ) async {
    await tester.pumpWidget(
      _harness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PlayerQualityButton(
              renditions: const [
                StreamRendition(height: 360, bitrate: 800000),
              ],
              selectedHeight: null,
              busy: false,
              onSelected: (_) {},
            ),
            PlayerAudioButton(
              tracks: const [
                StreamAudioTrack(key: 'it', label: 'Italiano'),
              ],
              activeKey: 'it',
              busy: false,
              onSelected: (_) {},
            ),
          ],
        ),
      ),
    );

    expect(find.byKey(const Key('quality-button')), findsNothing);
    expect(find.byKey(const Key('audio-track-button')), findsNothing);
  });
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/localization_test.dart test/stream_choices_test.dart test/player_stream_menu_test.dart`
Expected: FAIL — no `videoQuality` getter; the widget files do not exist.

- [ ] **Step 3: Add the four ARB keys and regenerate**

Add to each ARB near the player strings:

| key | it | en | de | es |
|---|---|---|---|---|
| `videoQuality` | Qualità video | Video quality | Videoqualität | Calidad de vídeo |
| `audioTrack` | Traccia audio | Audio track | Tonspur | Pista de audio |
| `qualityAuto` | Automatica | Auto | Automatisch | Automática |
| `audioOriginal` | Originale | Original | Original | Original |

Run: `flutter gen-l10n`
Expected: the generated getters appear in `lib/l10n/generated/app_localizations*.dart`.

- [ ] **Step 4: Implement the helper and the widgets**

- `stream_choices.dart`: the function above; ignore heights above or equal to `current` and return `null` when none is lower.
- `player_stream_menu.dart`: both widgets use `context.l10n` (`videoQuality`, `audioTrack`, `qualityAuto`, `audioOriginal`).
- Quality: `PopupMenuButton<int>` (`0` = auto, otherwise the height), tooltip `videoQuality`, child = `Icons.high_quality_rounded` + label, spinner when `busy`, menu items `qualityAuto` (check when `selectedHeight == null`) and `{height}p` per rendition (check on equality).
- Audio: `PopupMenuButton<String>`, tooltip `audioTrack`, child = `Icons.audiotrack_rounded` + the active track's `shortLabel` (first track when the key is missing), menu items with a check on `key == activeKey`, the label and a muted `audioOriginal` suffix for original tracks.
- Both return `SizedBox.shrink()` when fewer than two options; `enabled` also requires `!busy`.

- [ ] **Step 5: Run the tests to verify they pass**

Run: `flutter test test/localization_test.dart test/stream_choices_test.dart test/player_stream_menu_test.dart`
Expected: PASS.

- [ ] **Step 6: Commit**

```bash
git add lib/l10n lib/src/ui/player_stream_menu.dart lib/src/util/stream_choices.dart test/localization_test.dart test/player_stream_menu_test.dart test/stream_choices_test.dart
git commit -m "Add the player quality and audio track buttons"
```

---

### Task 6: Wire the picker into `PlayerPage`

**Files:**
- Modify: `lib/src/ui/player_page.dart`
- Test: `test/resumable_player_test.dart` (regression pin for the pause state)

**Interfaces:**
- Consumes: `PlayerQualityButton`, `PlayerAudioButton`, `nextLowerRenditionHeight`, `ResolvedStream.renditions/audioTracks/activeRenditionHeight/activeAudioTrackKey`, `MediaServer.publishRemote(audioTrack:)`.
- Produces: the player behavior described in the spec; no new public API.

- [ ] **Step 1: Pin the pause behavior the page relies on**

Add to `test/resumable_player_test.dart`:

```dart
  test('una riapertura in pausa non fa partire la riproduzione', () async {
    await player.open(
      Media(
        'https://example.com/video.m3u8',
        start: const Duration(seconds: 30),
      ),
      play: false,
    );
    await _flush();

    expect(decoder.plays, 0);
    expect(player.state.playing, isFalse);
  });
```

- [ ] **Step 2: Run the pin**

Run: `flutter test test/resumable_player_test.dart`
Expected: PASS — this behavior already exists; the page now depends on it for a switch made while paused.

- [ ] **Step 3: Wire the page**

In `player_page.dart`:
- Fields: `List<StreamRendition> _renditions = const []; List<StreamAudioTrack> _audioTracks = const []; int? _selectedRenditionHeight; int? _activeRenditionHeight; String? _selectedAudioTrackKey; String? _activeAudioTrackKey; bool _switchingStream = false;`
- `_adoptStreamChoices(ResolvedStream stream)` sets the lists and active fields, and when a selected height/key was not honored replaces it with the active one (or clears it when there is none).
- `_resolveWithCeiling()` passes `renditionHeight: _selectedRenditionHeight`, `audioTrackKey: _selectedAudioTrackKey`, and `preferMuxed` only when `_selectedRenditionHeight == null && ceiling != null && ceiling <= 360`.
- `_open` keeps the resolved stream and calls `_adoptStreamChoices`; `_refreshMedia` does the same.
- `_playbackUri` passes `audioTrack: _selectedAudioTrackKey` to `publishRemote`.
- `_buildStreamButtons(cast)` returns the two widgets (with `busy: _switchingStream`, `enabled: _ready`) unless the video is local or `cast.isConnected`; spread it into both `_buildAppBar` action lists, before the overflow/speed control.
- `_chooseRendition(int? height)` and `_chooseAudioTrack(String key)` update the explicit selection, then `_switchStream`; on failure restore the old value and toast `_friendlyError`.
- `_switchStream` captures `play = _player.isPlaybackIntended` and `position = _playbackPosition`, resolves via `_resolveStream()`, publishes, reopens `Media(..., start: position, play: play)` with the same extras and headers, restores the rate, updates the state (`_quality`, `_mediaUri`, `_streamKind`, `_externalAudioUri`, `_externalAudioLanguage`, `_hlsHeaders`, lists), reapplies volume normalization, and clears `_switchingStream`.
- `_onStreamExhausted` and `_onRenditionUnusable`: when `_selectedRenditionHeight != null`, set it to `nextLowerRenditionHeight(_renditions, selected)` (null when none) before the existing `_qualityCeiling` step and `recoverNow`.

- [ ] **Step 4: Run analysis and the test suite**

Run: `flutter analyze` and `flutter test`
Expected: no issues; all tests pass.

- [ ] **Step 5: Manual check on Windows**

Run the app on a real video with several renditions and audio tracks: switch to 720p (the picture reopens at the same position, footer says 720p), switch back to `Auto`, pick the original/dub audio and hear the change, pause and switch (stays paused), open a local file (no buttons), and cast (no buttons). Record what was checked in the commit message or the CHANGELOG.

- [ ] **Step 6: Commit**

```bash
git add lib/src/ui/player_page.dart test/resumable_player_test.dart
git commit -m "Switch rendition and audio track in the player"
```

---

### Task 7: Docs and final verification

**Files:**
- Modify: `CHANGELOG.md`
- Modify: `docs/TECHNICAL.md`
- Modify: `docs/superpowers/specs/2026-12-16-player-renditions-audio-tracks-design.md` (only if implementation changed a decision)

**Interfaces:** none.

- [ ] **Step 1: Write the changelog entry**

Add at the top:

```markdown
## Unreleased

### Added

- Playback: the player shows the video renditions and audio tracks listed in
  the HLS master, with two buttons next to the speed control. Picking a height
  or an audio track republishes the master reduced to that choice and reopens
  the video at the current position; `Auto` keeps the measured-bandwidth,
  360p-capped choice. The selection is per video and is not persisted; local
  files and casts have no buttons. Only H.264 renditions are listed, because
  VP9/AV1 over HLS is fragmented MP4 with `EXT-X-MAP` and the local segment
  server does not serve it reliably.
```

- [ ] **Step 2: Update `docs/TECHNICAL.md`**

In the playback resolution section, state that the master's rendition and audio lists are reported on `ResolvedStream`, that an explicit height skips the bandwidth probe and may exceed the 360p ceiling, that the audio key is applied per publication (`publishRemote(audioTrack:)`) and wins over the application language, and that the choice lives with the player page for the current video only.

- [ ] **Step 3: Run the whole verification**

Run:
- `dart format --output=none --set-exit-if-changed lib test`
- `flutter analyze`
- `flutter test`

Expected: format clean, no analyzer issues, all tests pass.

- [ ] **Step 4: Commit**

```bash
git add CHANGELOG.md docs/TECHNICAL.md docs/superpowers/specs/2026-12-16-player-renditions-audio-tracks-design.md
git commit -m "Document the rendition and audio track picker"
```
