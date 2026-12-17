# Changelog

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

## 2.7.6

### Changed

- Playback: the default quality cap is 360p on every platform, not only on
  Android. The ceiling applies to every resolution path (HLS and progressive),
  and the progressive fallback prefers a single muxed file at that size. A fast
  LAN made the bandwidth pick land on a 4K VP9 rendition, whose decoder cannot
  keep up: on Windows the audio played with no picture, and on a phone the
  player reopened the media again and again.
- Playback: the visionOS HLS requests use the application language in `hl`,
  `gl` and `Accept-Language` (watch page, master and variant playlists), with
  the application default (Italian) when none is configured. The client no
  longer sends `en-US` headers or falls back to English.
- Playback: the HLS rendition is now chosen from the bandwidth the device
  actually gets instead of always starting at the highest one. The resolver
  measures a real playlist download, keeps a 60% margin and picks the heaviest
  rendition that fits, never above the platform cap (360p on Android). Leaving
  libmpv to its default picked the 4K rendition: on a moto g(30) a ten minute
  video downloaded 110 MiB of 12 MB segments in a minute without showing a
  frame, and seeking could never land.
- Playback: the master playlist is reduced to the chosen rendition, with a
  single audio rendition. libmpv opened all sixteen variant playlists before
  the first segment (2.8 MiB, one playlist download per variant) and started at
  the top. Windows ships libmpv 0.36, which has no HLS variant selection and
  plays the largest picture in the master, so a second rendition would decide
  the quality. H.264 is preferred among renditions of the same size: YouTube
  serves VP9/AV1 over HLS as fragmented MP4 with an `EXT-X-MAP` init segment,
  which the local segment server did not serve reliably (the player reopened
  the media every few seconds); H.264 is plain MPEG-TS.
- Playback: HLS playlists are cached for a minute per entry, so the player
  reopening the same master does not download it again, and a local player
  reads segments while they arrive instead of waiting for the whole segment.
  DLNA renderers keep the buffered body with its length.
- Playback: the Android prebuffer waits for one second of media instead of four
  and the forward cache is 16 MiB / 10 s instead of 24 MiB / 45 s.

### Fixed

- Audio: a `#EXT-X-MEDIA` group can hold one rendition per language, and the
  master kept all of them with `DEFAULT=YES`. libmpv then opened the English
  auto-dub instead of the original track (for example on `UNZBqLYoucY`, where
  group 234 lists `en-US dubbed-auto` and `it original`). The master now keeps a
  single rendition: the application language first, then the original
  (`acont=original` in the rendition URI or `YT-EXT-XTAGS`), then the variant's
  first one. The same marker is now read from the URI, which is where YouTube
  puts it for manifests without `YT-EXT-XTAGS`.
- Playback: the bandwidth measurement reads at most 128 KiB of the lightest
  variant's playlist. A ninety minute video lists every segment and that
  playlist is over a megabyte: timing it by downloading all of it delayed the
  start it was meant to speed up.
- Playback: HLS playback no longer stops at the first segment on Android.
  `reconnect_streamed` makes FFmpeg treat the end of a segment without a length
  as a broken stream and re-read it forever; HLS now uses reconnects for
  network errors only.

## 2.7.5

### Fixed

- Playback: a video no longer restarts from the beginning about ten seconds
  after opening. The check that catches a player jumping to the end of a file
  treated ordinary playback past a seek target as such a jump and reopened the
  media at zero. It now only reacts when the position really lands at the end.
- HLS: segments are served whole with range support disabled. The origin
  answers a ranged segment request inconsistently, and a partial reply made the
  player misread init offsets (reported as a partial file).
- HLS: segments are always fetched from the start upstream and cut locally,
  so the bytes handed to the player keep the offsets it asked for.

## 2.7.4

### Changed

- Playback: videos are resolved through YouTube's visionOS client, which
  returns an HLS manifest instead of the progressive URLs that googlevideo
  throttles. Reading every segment of a 15 minute 1080p video served 330 MiB
  without a single refusal, where a progressive signed URL refused anything
  past 5-15 MiB. Long videos now play at full quality instead of stopping part
  way or dropping to the smallest rendition, and a ten minute skip lands and
  keeps playing.
- Playback: HLS is served through the local media server on loopback. The
  server rewrites the playlists, fetches the segments itself and cuts the exact
  slice a player asks for, because googlevideo answers a ranged request for a
  segment with the whole segment. Segment content types are taken from the
  `file` parameter, so MPEG-TS and fragmented MP4 are distinguished.

### Fixed

- Audio: the HLS master playlist marks every audio rendition as
  `DEFAULT=NO`, so a player could pick the English auto-dub. The original track
  is now promoted to the default one.

## 2.7.3

### Fixed

- Playback: a rendition is now chosen from the bytes the origin actually
  serves, not by stepping down one at a time. When a signed URL is refused,
  the proxy reports how much it served in total and the page reopens at the
  current position with the largest rendition that fits, so playback reaches
  the end instead of stopping or dropping to the smallest one.
- Playback: a demuxer that cannot read the requested bytes jumps to the end of
  the file; that jump no longer moves the remembered position, and a stream
  that ends far before its duration is reported as unusable for that position
  instead of leaving the picture at the end.
- Seeking: mpv seeks exactly (`hr-seek`) when the media is reopened, so a
  fallback no longer repeats the previous few seconds.

### Added

- A long-playback probe that measures backward position jumps and seconds of
  frozen picture, for the field reports about repeated video and audio that
  keeps playing while the picture stops.

## 2.7.2

### Fixed

- Playback: a rendition whose signed URL cannot serve the whole video now
  falls back to a smaller one and continues from the current position instead
  of stopping part way. For example, a 73-second video whose 1080p URL served
  14 of its 18 MiB froze at about 1:04; it now plays to the end after stepping
  down to a rendition that fits. The missing bytes do not exist for that
  rendition: the proxy cannot recover them, so the only way to finish is a
  smaller stream.

## 2.7.1

### Changed

- Playback: while a signed URL is serving bytes, the proxy resolves the next
  one in the background and keeps it ready, so a stream that hits the end of
  its URL window no longer waits for a full resolution before the next range
  is requested. A continuous read of 132 MiB went from 3.1 s of stalled
  transfer to none, and seeks shortened from several seconds to one or two.

## 2.7.0

### Added

- Playback: progressive streams are opened through a local loopback proxy.
  Every request is rewritten into a bounded byte range and successive ranges
  are chained into one continuous response, so the player keeps absolute
  offsets and seeking works. When a signed URL has served its window, the proxy
  asks for a fresh one and retries the same offset.
- Seeking: a jump that cannot start playing reopens the media at the requested
  position, and a jump that lands at the end of the file (containers whose seek
  index sits at the end) is recovered at the requested point. When the position
  is not available at all, the player shows the usual recoverable error instead
  of staying frozen or jumping to the end.
- A live Windows probe for bookmark and +/-10-second seeks, plus a 10-minute
  skip, with an optional resolution cap.

### Fixed

- "Video <id> returned 403 (stream: <itag>)" for videos whose media URLs
  reject `HEAD`, a `GET` without `Range`, and open-ended ranges: stream
  probing now uses a one-byte ranged `GET`, and playback uses bounded ranges.
- Split streams (video-only plus separate audio) no longer lose their audio
  track: the external audio is proxied like the video, and ranges that would
  run past a file or past a signed URL's window are resized instead of
  rejected.
- The version fallback used by local builds matches the published version.

## 2.6.1

### Fixed

- Android: release APKs are signed with a stable release key, so an update
  installs over the installed app instead of requiring an uninstall that lost
  the registered channels. The first release signed this way still needs one
  last uninstall; the channels can be re-imported from the Google Takeout CSV.

## 2.6.0

### Added

- Lists: every row shows the video cover, with the title on a subtle band so
  it reads as a title strip. Covers are downloaded once and cached on disk in
  the application support folder, so lists keep their covers across restarts
  and stay readable offline; a missing or failed download shows a placeholder
  instead. The cast overlay reuses the same cached file instead of fetching it
  again.
- Settings: a **Covers** switch (on by default) turns the covers off and
  restores the plain text rows.

## 2.5.10

### Added

- Lists: video duration is shown in the feed, RSS history, Watch later, Saved
  and channel lists. The RSS feed does not expose it, so Expeditus reads it from
  the public watch page lazily (together with the tags), limited to three
  concurrent requests and cached in SQLite. Unknown lengths are cached too, so a
  live stream does not trigger repeated lookups.

## 2.5.9

### Added

- Playback: videos keep playing when the app is minimized or sent to the
  background on Windows and Android. Android starts a `mediaPlayback`
  foreground service from the first lifecycle event, with a low-priority
  notification, and stops it when the app returns, playback ends or the player
  closes. Desktop needs no service; the player page no longer pauses on
  background lifecycle events.

## 2.5.8

### Added

- Playback: local and offline video files are measured on their first
  10 seconds and the mixer is raised with a peak-limited gain (up to +6 dB).
  The measurement runs in a hidden `ao=pcm` libmpv instance, never opens the
  audio device, and is cached by file size/mtime. Streamed YouTube playback is
  untouched: YouTube already normalizes it, and a second request for a signed
  stream could invalidate the one the player is using.
- Settings: a **Raise volume** switch turns the normalization on or off.

## 2.5.7

### Fixed

- Playback: muxed and HLS streams remain the first choice. A separate
  video-only/audio-only rendition is used only when no muxed/HLS stream exists,
  avoiding HTTP 403 failures from split Android-client URLs.
- Playback: when a split stream is required, H.264 is preferred over VP9 and
  AV1, fixing videos that failed to open with the highest-bitrate codec.

## 2.5.6

### Fixed

- Playback: non-fatal mpv network and decoder errors no longer replace the
  video with an error screen while audio keeps playing. Transient events are
  ignored, decoder failures trigger a bounded reopen, and the player is paused
  only when playback really cannot continue.
- Playback: a stream watchdog now renews expired or stalled URLs at the current
  position, with backoff, a lower-quality fallback and a final muxed-stream
  attempt. Long pauses, device sleep, backgrounding and network changes recover
  without closing the player.
- Playback: stream resolution after a long pause is retried and reports progress
  in the player instead of failing on the first transient error.
- Playback: position updates that land ahead of a seek target are accepted, and
  a keyframe behind the target is accepted after a short settling time.
- Caching: mpv now prebuffers a few seconds before starting and keeps 45/90
  seconds of read-ahead, with separate forward/backward cache budgets and
  best-effort HTTP reconnects. The on-disk cache is disabled because the
  bundled libmpv can log `Failed to create file cache` on every open.
- Playback: the startup watchdog no longer reopens a stream only because a
  non-fatal error was logged while the position is still advancing. This
  removes a false recovery loop observed during live playback.
- Watch state: an early end caused by a stream error no longer marks the video
  as watched.
- Audio: YouTube player requests now use the application language, so the
  original audio track wins over the English auto-dub. Videos that only expose
  separate video/audio tracks now play the video and the original audio
  together instead of falling back to audio-only.

## 2.5.5

### Fixed

- Playback: renew expired streams and streams paused for at least two minutes
  before resuming, preserving the pause point even if Android resets the decoder.
- Stream startup: race the fast YouTube clients on Android, briefly prefer a
  nearby HLS result, and close the slower extraction instead of waiting for it.
  Fallback attempts time out and release their HTTP connections.
- Android: prefer HLS up to 720p and reduce each demuxer cache limit to 16 MiB.
  Quality labels still describe the selected stream, including 360p fallbacks.
- Reuse one video controller across retries, cancel stream resolution on page
  close, and prevent delayed loads from starting playback in the background.

## 2.5.4

### Fixed

- Android: after the app stays in the background, playback resumes from the
  exact paused position, even when the decoder has reset. The saved second is
  applied while the media loads, avoiding the post-open seek and its delay.

## 2.5.3

### Fixed

- Bookmarks and notes now use the playback position at the moment the add-note
  action or the chapters and bookmarks page is opened, instead of the position
  when the note is saved.

## 2.5.2

### Fixed

- Windows: use the Expeditus app icon for the title bar, taskbar, executable
  and installer instead of the default Flutter logo.

## 2.5.1

### Fixed

- DLNA: removed periodic drift correction, which could seek the TV backwards
  or cause visible replays during buffering and slow position queries.
- DLNA: the muted local player now resumes from the renderer's current
  position after the handshake instead of the pre-cast position.
- SponsorBlock: skips only seek the renderer forward, so a TV that is already
  past the segment is never rewound.

## 2.5.0

### Added

- Localized interface in Italian, English, German, and Spanish, with an
  in-app language selector (including a "System" option) and persisted
  preference.
- Localized dates, relative times, plurals, update/cast errors, and all
  remaining UI copy.

## 2.3.2

Pipeline di release senza job di test.

### Removed

- Rimosso il job `test` (`flutter analyze` + `flutter test`) dalla pipeline di
  release: il build dell'APK Android non dipende più dai test.

## 2.3.1

Sidebar responsive per Android e test visivi.

### Added

- La sidebar collassa in un rail di sole icone sugli schermi stretti (telefono
  in portrait o landscape), lasciando spazio al contenuto.
- Header e barra di stato adattivi sui telefoni: ricerca a larghezza piena,
  scorciatoie da tastiera nascoste, testi ellissizzati.
- Golden test per la sidebar (telefono portrait/landscape e desktop).
- Screenshot test di integrazione per il dispositivo Android.
- Il job di release Android esegue `flutter analyze` e `flutter test` (solo
  test eseguibili senza emulatore o device fisico) prima del build dell'APK.

### Fixed

- Test di rate-limit degli aggiornamenti reso deterministico (niente più
  dipendenza dall'orologio di sistema).

## 2.3.0

Android support.

### Added

- Android platform: the app builds and runs as an Android APK.
- Android DLNA discovery: a `WifiManager.MulticastLock` is held during SSDP
  discovery so the OS does not drop multicast packets, and the search is sent
  from every IPv4 interface.
- Network permissions and cleartext HTTP for local DLNA device descriptions
  and the media proxy.
- Android interface names (`wlan0`, `rmnet`, `tun`, …) are recognised when
  choosing the LAN address for the media server.
- The desktop window setup is skipped on Android.
- The release workflow now builds and publishes an Android APK alongside the
  Windows installer.

## 2.2.1

Fix DLNA discovery on multi-homed Windows machines.

### Fixed

- SSDP discovery now sends `M-SEARCH` from every IPv4 interface instead of a
  single wildcard socket. On machines with Wi-Fi plus virtual adapters
  (Hyper-V, VMware) the search could leave from the wrong adapter and never
  reach the TV's subnet.

## 2.2.0

Automatic network setup and troubleshooting for DLNA discovery.

### Added

- Windows network detection: when no DLNA device is found and the active
  network is categorised as **Public**, the cast dialog offers a
  **Rendi la rete privata** button that switches it to Private through UAC
  and repeats the search. Discovery is blocked on Public networks because
  Windows applies the built-in Network Discovery rules only to Private
  networks.
- A troubleshooting checklist in the cast dialog when no device is found
  (TV on and on the same network, network Private, DLNA renderer enabled on
  the TV, firewall access).

## 2.0.0

DLNA casting to TVs and MediaRenderers on the local network.

### Added

- Cast button in the player with the standard cast / cast-connected icons.
- SSDP discovery of DLNA MediaRenderers, cached in the app and repeatable with
  a refresh button. Devices without an AVTransport service are ignored.
- Device connection through UPnP AVTransport (SOAP), with connection spinner,
  clear error messages and retry.
- Local media proxy: downloaded files are served from disk, remote YouTube
  streams are proxied with Range support, and HLS playlists are rewritten so
  variants and segments keep pointing at the PC.
- DIDL-Lite metadata with title, video class, protocol info and YouTube
  thumbnail as album art.
- Poster with a play symbol when the renderer has not confirmed playback yet.
- Every video opened while connected is cast to the TV. Local playback is
  paused during the handshake and resumes, muted, when the TV starts.
- App audio stays muted for the whole TV connection, including buffering and
  errors. It returns only on disconnect or **Riproduci solo qui**.
- Play/pause mirroring, seek forwarding and drift correction against the
  renderer.
- Windows Firewall detection: when the TV cannot reach the local proxy, the
  app offers a **Consenti accesso rete** button that adds an inbound rule
  through UAC (`netsh`, scoped to the Expeditus executable, all profiles).

### Tests

- Hermetic DLNA unit tests for parsing, SOAP, DIDL metadata, the local media
  proxy, cast state and the firewall service. They use fakes, `MockClient` and
  loopback servers, so CI does not need a TV, multicast or firewall changes.
- Live TV verification remains manual and is not part of the repository test
  suite.
