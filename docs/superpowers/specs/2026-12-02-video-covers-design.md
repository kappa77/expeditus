# Video covers with a title strip

Design note, 2026-12-02. Small change.

## Intent

Every list row gets the video cover, and the title sits on a subtle band so it
reads as a title strip rather than plain text. A setting turns the covers off,
because the feed stays deliberately quiet for people who chose Expeditus for
that.

## Goals

- One 16:9 cover per row in every list that uses `VideoRow`: latest feed, RSS
  history, Watch later, Saved, Downloads, channel lists, local videos.
- The title sits on a band (`surfaceAlt` at low opacity) inside the text column.
- Covers are fetched once and kept on disk, so the list works offline and does
  not download the same image on every start.
- `Impostazioni > Lettura` gets `Copertine` (on by default) that restores
  exactly today's rows.
- The cast overlay reuses the same cache instead of fetching again.

## Non-goals

- No covers in the player page, the outline dialog, notifications or the DLNA
  metadata (the DIDL document keeps its current album art handling).
- No full-bleed poster rows (the YouTube-style card was rejected: it costs too
  much list density on desktop).
- No per-view or per-channel cover preference, no cover size setting.
- No new package.

## Anti-goals (a failure even if it works)

- The list waiting on the network: rows render immediately with a placeholder.
- A request per rebuild or per scroll.
- Unbounded disk growth.
- Any test or golden that depends on reaching i.ytimg.com.

## Constraints

- Desktop and Android from the same widget tree; compact rows exist.
- Strings in en, it, de, es with the generated localizations committed.
- `flutter analyze` clean, `dart format` clean, existing tests green.

## Approaches considered

**Row layout.** (A) full-width YouTube card with the title over the image;
(B) thumbnail on the left, banded title in the text column; (C) cover with a
caption bar underneath. Picked **B**: it keeps the information order the app
already has and only grows the row by ~10dp, where A drops the desktop list from
about seven rows to three.

**Image source.** (1) bare `Image.network`; (2) in-house disk cache over the
existing `http` client; (3) `cached_network_image`. Picked **2**: no new
dependency, survives restarts and offline, and lets widget tests run without
touching the network.

## How it works

**`lib/src/services/cover_cache.dart`** — `CoverCache` with an injectable
`http.Client`, an injectable directory provider (default
`ApplicationSupport/covers`), and an in-memory `Set` of failed ids.

- `Future<File?> local(String id)` returns the cached file or `null`; never
  throws.
- `Future<File?> ensure(String id, String url)` returns the cached file, else
  downloads it once (in-flight futures are shared per id), writes
  `<id>.jpg` through a temp file and a rename, then evicts the oldest files
  beyond 200 entries. Failures are remembered for the session and never retried
  in a loop.
- Ids are sanitized to `[A-Za-z0-9_-]`, truncated; empty ids and non-http URLs
  are rejected. Local videos never have a cover.
- A 10s timeout per request; no keep-alive loops, no retries.

**`lib/src/ui/video_cover.dart`** — `VideoCover{size, cover, radius}`: a
`ClipRRect` + `AspectRatio(16/9)` that shows the cached file once `CoverCache`
resolves it and a `surfaceAlt` tile with `movie_outlined` until then, or forever
when there is no cover. No `Image.network` anywhere, so widget tests and goldens
stay deterministic.

**`lib/src/ui/video_row.dart`**

- New `showCovers` flag (default `true`) and the cover slot:
  160x90 on desktop rows, 120x68 in compact rows, radius 6, 12dp gap.
- With covers off the row is unchanged from today.
- Title keeps its style and gains a band: `surfaceAlt` at 0.55 alpha, 8dp
  horizontal and 3dp vertical padding, 4dp radius, clipped to the column width.
- The accent bar, channel line, date, description, duration and actions keep
  their positions; the row grows only by the cover's height (min height 96 to
  106 desktop, 90 compact).

**`lib/src/ui/cast_waiting_cover.dart`** — the poster becomes `VideoCover` with
`fit: cover` and the existing scrim, so the overlay no longer refetches.

**State and settings** — `AppState.showCovers` (default `true`), loaded from the
`showCovers` setting, `setShowCovers(bool)` writes it. `settings_dialog.dart`
adds a `SwitchListTile` with key `settings-show-covers` after "Nascondi
descrizioni"; `home_screen.dart` passes `state.showCovers` into `VideoRow`.

**Strings** — `showCovers` and `showCoversSubtitle` in all four ARB files, then
`flutter gen-l10n`.

## Tests

- `test/cover_cache_test.dart`: downloads once and serves from disk; a second
  request does not hit the client; concurrent calls share one fetch; failures
  are remembered; eviction past 200 files; no directory means no cover; ids are
  sanitized; local videos and non-http URLs are skipped.
- `test/video_row_covers_test.dart`: cover slot and title band present when
  enabled; absent when disabled; placeholder when the cache is empty.
- `test/cast_waiting_cover_test.dart`: updated to the `VideoCover` poster.
- `test/home_responsive_golden_test.dart`: goldens regenerated with the
  placeholder tile, since the harness has no network.

## Documentation

`README.md` drops "no thumbnails in the feed" and documents the covers and the
toggle; `docs/TECHNICAL.md` gains the service row and the row layout;
`CHANGELOG.md` gets the entry under a new version.

## Left to the builder

Exact band alpha and cover radius (tune against the theme), the eviction limit
beyond 200, and whether the placeholder is an icon or a channel-colored tile.
