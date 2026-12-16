# Playback renditions and audio tracks — design

## Intent

The player decides quality and audio once, when the stream is resolved: the HLS
master is reduced to one rendition (measured bandwidth, 360p ceiling) and one
audio rendition (application language, then the original). The user cannot see
what the video offers, nor switch to a higher rendition or another audio track
while watching. Two small buttons in the player make both choices visible and
selectable, for the current video only.

## Goals, non-goals, anti-goals

- Goals: the player shows the available renditions and audio tracks; the user
  picks one with two dedicated buttons; the choice survives a recovery and is
  reflected in the button labels; the automatic choice stays the default.
- Non-goals: subtitles, a global quality/audio setting, per-video persistence in
  the database, switching the audio track of a DLNA renderer (the renderer
  resolves its own stream), downloads.
- Anti-goals: a menu entry that silently plays nothing (VP9/AV1 over HLS), a
  manual choice that is silently overridden by the automatic step-down without
  updating the UI, a second player or a duplicated stream in memory.

## Constraints

- Renditions are limited to H.264 variants. YouTube serves VP9/AV1 over HLS as
  fragmented MP4 with an `EXT-X-MAP` init segment, which the local segment
  server does not serve reliably (the player reopens the media every few
  seconds). This is also why the automatic ceiling is 360p.
- A change of rendition or audio track needs the master played again: the local
  server rewrites the master to the selected variant and the selected audio
  rendition, and the player reopens at the current position. No second player.
- The two buttons are per video and live with the player page; a new video
  starts from `Auto` and the application language. No database setting.
- Only the local player is affected. While casting, the renderer has its own
  stream and the buttons are hidden.

## Approaches

- **A. Resolve again with the chosen options (chosen).** The page stores the
  explicit rendition height and audio key, resolves the stream again with them,
  publishes a new reduced master and reopens the player at the current
  position. Reuses the existing resolution, proxy and reopen paths; works for
  the HLS and the progressive fallback; picks up a fresh URL if the old one
  expired. Costs one resolve (watch page, player request, master) per switch.
- B. Reuse the resolved master and only republish it. Saves the watch-page and
  player requests, but keeps two sources of truth for the current stream, only
  works for the visionOS HLS path, and still needs a resolve when the URL has
  expired or the progressive fallback is in use. Rejected: the saved few hundred
  milliseconds do not pay for the extra state.
- C. A global setting (quality and audio language in Settings). Rejected by the
  user: the choice is per video.

## Design

### Model

`ResolvedStream` gains:

- `List<StreamRendition> renditions` — the selectable heights, ascending, H.264
  preferred, one entry per height (the highest bitrate at that height).
- `List<StreamAudioTrack> audioTracks` — the audio renditions the manifest
  offers, with a stable key (language when present, otherwise the name), a
  display label and the original marker.
- `int? activeRenditionHeight` — the height actually chosen (including the
  automatic pick).
- `String? activeAudioTrackKey` — the audio rendition actually chosen by the
  selection rules.

The lists are empty when the stream offers no choice (local files, muxed
progressive streams with a single track). `StreamAudioTrack.key` is what the
page sends back; `MediaServer` matches it against `LANGUAGE` first, then
`NAME`.

### Reading the master

`VisionOsHls.resolve` keeps the master text it already downloads for the
variant choice and parses it once:

- variants: bandwidth, height, codec rank, URI (existing `_parseVariants`);
- audio renditions: group, language, name, original marker, line index.

A new shared helper (`lib/src/services/hls_audio.dart`) parses and selects the
audio renditions; both `VisionOsHls` (for the menu and the active track) and
`MediaServer` (for the rewrite) use it, so the menu and the played track cannot
disagree. Selection order: explicit key, requested application language,
original, variant group, first.

Explicit height: `VisionOsHls` picks the highest-bitrate H.264 variant at that
height (never a higher one when the height is absent); the bandwidth probe is
skipped. Without an explicit height the current measured-bandwidth choice under
the 360p ceiling is unchanged.

### Server

`CastMediaServer.publishRemote` gains an optional `audioTrack` (the key). It is
stored on the entry and wins over the server's `preferredAudioLanguage` when the
master is rewritten; the variant's `AUDIO` group is pointed at the chosen
rendition, as the current application-language choice already does. The existing
maximum-variant-bitrate reduction stays: exactly one variant and one audio
rendition reach the player.

### Player UI

Two compact `PopupMenuButton`s in the app bar, next to the speed control, in
both the wide and the compact layout:

```
┌───────────────────────────────────────────────────────────┐
│ ‹  Titolo del video          [360p ▾] [IT ▾]  [1.00×] [⋮] │
└───────────────────────────────────────────────────────────┘

360p ▾                    IT ▾
✓ Auto                    ✓ Italiano (originale)
  144p                      English (dubbed-auto)
  240p                      Deutsch (dubbed-auto)
  360p
  480p
  720p
```

- Quality button: label `Auto` or `{height}p`; menu with `Auto` plus the
  available heights (`StreamRendition`s). `Auto` is the current
  measured-bandwidth choice under the ceiling; an explicit height may exceed
  the 360p ceiling, because the user asked for it.
- Audio button: label is the short code of the active track (`IT`, `EN`,
  `Originale` when there is no language); menu lists the available tracks with
  their names/languages, checkmark on the active one.
- Hidden when the video is local, when casting, or when the list has fewer than
  two entries. The menu closes and the button shows a small progress state while
  the switch is in flight.
- The switch preserves the position (and pause state): resolve with the
  overrides, publish, reopen at the current position, reapply the playback rate
  and the volume normalization. On failure, restore the previous choice and show
  the friendly error toast.
- Automatic step-down after an exhausted or unusable rendition updates an
  explicit choice to the next lower available rendition, and the quality button
  follows; if no rendition remains, the error path is unchanged.

### Localization, docs, tests

- New l10n keys for the two tooltips, `Auto`, `Originale` and the section
  titles, in `app_it/en/de/es.arb` (generated files regenerated).
- `docs/TECHNICAL.md` and `CHANGELOG.md` updated.
- Unit tests: HLS audio parse/selection; `VisionOsHls` rendition list, explicit
  height (H.264 preferred), audio list and active track; resolver overrides and
  progressive lists; `MediaServer` per-publication audio track and its master
  rewrite. A widget test for the two menu buttons (options, checkmarks,
  callbacks, hidden when fewer than two options), extracted into a small widget
  file so it does not need a native player.

## Left to the builder

The exact widget names, the internal name of the audio key on the resolver and
server, the spacing of the two app-bar buttons, and the wording of the l10n
strings in the four languages.
