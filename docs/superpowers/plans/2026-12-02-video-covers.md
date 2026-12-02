# Video covers with a title strip — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Show the video cover in every list row, with the title on a subtle band, behind a `Copertine` setting that restores today's plain rows.

**Architecture:** A disk-backed `CoverCache` service fetches YouTube thumbnails once over the existing `http` client and keeps them in `ApplicationSupport/covers`. A `VideoCover` widget renders the cached image or a deterministic placeholder, never a network image, so widget tests and goldens stay offline. `VideoRow` places the cover on the left and wraps the title in a banded container; `AppState.showCovers` (default on) drives it and a `SwitchListTile` in settings flips it.

**Tech Stack:** Flutter/Dart, `http`, `path_provider`, `flutter_test`, `MockClient` from `package:http/testing.dart`.

**Spec:** `docs/superpowers/specs/2026-12-02-video-covers-design.md`

## Global Constraints

- No new package: use `http`, `path`, `path_provider` already in `pubspec.yaml`.
- No `Image.network` anywhere; every cover goes through `CoverCache`.
- Strings in en, it, de, es; run `flutter gen-l10n` and commit `lib/l10n/generated/`.
- `dart format` clean, `flutter analyze` clean, full `flutter test` green.
- Covers default on; the setting key is `showCovers`, value `'1'`/`'0'`.
- Comments and identifiers in English, UI copy in the four languages.

## Review Focus

- **No network / slow network:** rows render immediately with the placeholder; no exception reaches the UI. _Pinned in Task 1 (failure test) and Task 2 (placeholder test)._
- **Hostile or odd video ids:** ids containing `/`, `..`, spaces or nothing at all never escape the cache directory and never crash. _Pinned in Task 1 (sanitize test)._
- **Repeated failures (deleted or private videos):** one attempt per video per session, no retry storm while scrolling. _Pinned in Task 1 (negative cache test)._
- **Narrow window with a long title:** the banded title wraps to two lines without a `RenderFlex` overflow. _Pinned in Task 4 (narrow-width test)._
- **Unwritable or missing cache directory:** the list still renders with placeholders. _Pinned in Task 1 (directory error test)._

---

### Task 1: `CoverCache` service

**Files:**
- Create: `lib/src/services/cover_cache.dart`
- Test: `test/cover_cache_test.dart`

**Interfaces:**
- Consumes: nothing (uses `package:http`, `dart:io`, `path_provider`).
- Produces:
  - `class CoverCache { CoverCache({http.Client? client, Future<Directory> Function()? directoryProvider, int maxEntries = 200, Duration timeout = const Duration(seconds: 10)}); Future<File?> local(String id); Future<File?> ensure(String id, String url); Future<void> close(); static String? sanitizeId(String id); }`
  - Default `directoryProvider` returns `Directory(p.join((await getApplicationSupportDirectory()).path, 'covers'))`, created recursively.
  - `local` returns the cached file or `null`, never throws.
  - `ensure` returns the cached file, or downloads it once, or `null` on any failure (and remembers the failure for the session).
  - `sanitizeId` maps to `[A-Za-z0-9_-]`, truncates at 80, returns `null` for an empty result.

- [ ] **Step 1: Write the failing test**

`test/cover_cache_test.dart`, `TestWidgetsFlutterBinding.ensureInitialized()` in `main`, a `setUp` that creates a temp dir, a `MockClient` that records URLs and returns configurable responses, and a helper `CoverCache cacheFor(Directory dir, http.Client client, {int maxEntries = 200})`.

Tests, in Italian names matching `test/` style:

```dart
test('scarica una volta e poi serve il file dal disco', ...);
  // first ensure returns a File that exists with the response bytes
  // second ensure returns the same path and urls.length == 1
  // local(id) returns the same file
test('due richieste concorrenti condividono un solo download', ...);
  // Future.wait([ensure, ensure]) → urls.length == 1, same path
test('un errore HTTP non lascia file e non viene ritentato', ...);
  // MockClient 404 → ensure == null, File does not exist
  // second ensure → null, urls.length == 1
test('la cartella con più di maxEntries file espelle i più vecchi', ...);
  // maxEntries: 2, ensure three ids 'a','b','c' with spaced mtimes
  // '<dir>/a.jpg' is gone, 'b.jpg' and 'c.jpg' exist
test('una cartella non scrivibile non fa esplodere la cache', ...);
  // directoryProvider throws FileSystemException → ensure/local return null
test('gli id ostili restano dentro la cartella delle copertine', ...);
  // id '../evil' and '../../x' → path.dirname(path) == dir.path
  // id '' → ensure == null and urls.isEmpty
test('url non http e video locali non vengono scaricati', ...);
  // ensure('v', 'file:///c:/a.mp4') → null, urls.isEmpty
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/cover_cache_test.dart`
Expected: FAIL — `Error: Couldn't resolve the package 'expeditus' … cover_cache.dart` / `CoverCache isn't defined`.

- [ ] **Step 3: Implement `lib/src/services/cover_cache.dart`**

Signatures as in Interfaces. One line each on the parts the tests leave open: keep an in-flight `Map<String, Future<File?>>` so concurrent calls share one future; write to `<id>.jpg.tmp` then `rename`; after a successful write, when the directory holds more than `maxEntries` `.jpg` files, delete the ones with the oldest `stat().modified`; a `Set<String> _failed` short-circuits later calls; `ensure` returns `null` for non-`http`/`https` URLs and for `sanitizeId(id) == null`; `close()` closes the client only when the cache created it.

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/cover_cache_test.dart`
Expected: PASS, 7 tests.

- [ ] **Step 5: Commit**

```bash
git add lib/src/services/cover_cache.dart test/cover_cache_test.dart
git commit -m "Add a disk-backed cache for video covers"
```

---

### Task 2: `VideoCover` widget

**Files:**
- Create: `lib/src/ui/video_cover.dart`
- Test: `test/video_cover_test.dart`

**Interfaces:**
- Consumes: `CoverCache.local(id)` and `CoverCache.ensure(id, url)` from Task 1; `VideoItem.thumbnailUrl`, `VideoItem.isLocal` (`lib/src/models.dart`).
- Produces: `class VideoCover extends StatefulWidget { const VideoCover({super.key, required this.cache, required this.video, this.radius = 6, this.fit = BoxFit.cover, this.placeholderIconSize = 18}); }` — fills its parent, clips with `radius`, shows `Image.file` once the cache resolves a file and a `surfaceAlt` tile with `Icons.movie_outlined` otherwise. Reloads when `widget.video.id` changes.

- [ ] **Step 1: Write the failing test**

`test/video_cover_test.dart`, with a temp `CoverCache` wired to a `MockClient` returning empty 200 responses, a `_pump(tester, VideoCover)` helper inside a `MaterialApp` + `SizedBox(width: 160, height: 90)`:

```dart
testWidgets('senza copertina in cache mostra la piastrella segnaposto', ...);
  // pump, pumpAndSettle
  // find.byIcon(Icons.movie_outlined) == findsOneWidget
  // find.byType(Image) == findsNothing
testWidgets('con la copertina in cache mostra l immagine', ...);
  // seed: cache.ensure(id, url) with MockClient returning a 1x1 PNG
  // pump, pumpAndSettle
  // find.byType(Image) == findsOneWidget, icon is gone
testWidgets('un errore di download non rompe il widget', ...);
  // MockClient throws ClientException
  // pump, pumpAndSettle → placeholder, tester.takeException() == null
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/video_cover_test.dart`
Expected: FAIL — `VideoCover` / `video_cover.dart` not found.

- [ ] **Step 3: Implement `lib/src/ui/video_cover.dart`**

`StatefulWidget`; `initState` calls `_load()`; `_load` awaits `cache.local(id)` first and only calls `cache.ensure(id, video.thumbnailUrl)` when that returns `null` and `!video.isLocal`; guard `if (!mounted) return;` before `setState`; `didUpdateWidget` reloads when the id changes. Placeholder is a `ColoredBox(color: ExpeditusColors.surfaceAlt)` with a centered muted `Icons.movie_outlined`.

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/video_cover_test.dart`
Expected: PASS, 3 tests.

- [ ] **Step 5: Commit**

```bash
git add lib/src/ui/video_cover.dart test/video_cover_test.dart
git commit -m "Add the VideoCover widget with an offline placeholder"
```

---

### Task 3: `AppState.showCovers` and the cache on the state

**Files:**
- Modify: `lib/src/state/app_state.dart` (constructor ~line 40, `final` fields ~line 60, settings load ~line 200, setters ~line 863)
- Test: `test/show_covers_test.dart`

**Interfaces:**
- Consumes: `CoverCache` from Task 1.
- Produces: `AppState.coverCache` (`final CoverCache`, constructor parameter `CoverCache? coverCache`) and `AppState.showCovers` (`bool`, default `true`, loaded from the `showCovers` setting) plus `Future<void> setShowCovers(bool value)`.

- [ ] **Step 1: Write the failing test**

`test/show_covers_test.dart`, same temp-database harness as `test/update_state_test.dart` (a `createState({CoverCache? coverCache})` helper that builds `AppState(db, coverCache: …)`, awaits `init()`, waits 50ms for the unawaited refresh, and registers `state.dispose` in `addTearDown`):

```dart
test('le copertine sono accese di default', ...);
  // createState() → showCovers == true
test('l interruttore viene salvato e ricaricato', ...);
  // await state.setShowCovers(false)
  // (await db.getSettings())['showCovers'] == '0'
  // createState() on the same db → showCovers == false
test('lo stato espone la cache delle copertine', ...);
  // createState(coverCache: injected) → identical(state.coverCache, injected)
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/show_covers_test.dart`
Expected: FAIL — `showCovers` / `coverCache` / `setShowCovers` are not defined.

- [ ] **Step 3: Implement in `lib/src/state/app_state.dart`**

Constructor gains `CoverCache? coverCache` and assigns `coverCache = coverCache ?? CoverCache()`; the field is `final CoverCache coverCache;`. Next to `hideDescriptions`: `bool showCovers = true;`; in the settings load block: `showCovers = settings['showCovers'] != '0';` (absence means on); next to `setHideDescriptions`: the symmetrical setter writing `'1'`/`'0'` and calling `_notify()`.

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/show_covers_test.dart`
Expected: PASS, 3 tests.

- [ ] **Step 5: Commit**

```bash
git add lib/src/state/app_state.dart test/show_covers_test.dart
git commit -m "Add the showCovers setting to AppState"
```

---

### Task 4: Cover and title band in `VideoRow`

**Files:**
- Modify: `lib/src/ui/video_row.dart` (constructor and row layout), `lib/src/ui/home_screen.dart:42` and `:1195` (row height and wiring), `test/local_videos_ui_test.dart` (inject an offline cache so the suite never reaches `path_provider`)
- Test: `test/video_row_covers_test.dart`

**Interfaces:**
- Consumes: `VideoCover` (Task 2), `AppState.showCovers` and `AppState.coverCache` (Task 3).
- Produces: `VideoRow` gains `final bool showCovers;` and `required final CoverCache coverCache;` (both required, callers updated). Cover keys: `ValueKey('video-cover-${video.id}')`; band key: `ValueKey('video-title-band-${video.id}')`.

- [ ] **Step 1: Write the failing test**

`test/video_row_covers_test.dart`, a `_pump(tester, {required bool showCovers, VideoItem? video, double width = 900})` helper that builds `MaterialApp` + `Scaffold` + `SizedBox(width: width)` + `VideoRow(...)`, with a temp-dir `CoverCache` backed by a `MockClient` returning 404, and `onTap`/`onPlay` no-ops:

```dart
testWidgets('con le copertine accese la riga mostra cover e striscia', ...);
  // showCovers: true
  // find.byKey(ValueKey('video-cover-v1')) == findsOneWidget
  // find.byKey(ValueKey('video-title-band-v1')) == findsOneWidget
  // find.byIcon(Icons.movie_outlined) == findsOneWidget
testWidgets('con le copertine spente la riga torna al testo', ...);
  // showCovers: false
  // both keys findsNothing, find.byType(VideoCover) findsNothing
testWidgets('anche i video locali hanno lo slot della copertina', ...);
  // video with localPath set → cover key present, placeholder icon present
  // the cache client received no request
testWidgets('un titolo lungo in una finestra stretta non sborda', ...);
  // width: 320, long 120-char title
  // tester.takeException() == null, find.text(longTitle) findsOneWidget
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/video_row_covers_test.dart`
Expected: FAIL — `VideoRow` has no `showCovers`/`coverCache` parameter.

- [ ] **Step 3: Implement**

In `VideoRow`, add the two parameters. In the `Row` children, before the accent bar: when `showCovers`, a `SizedBox(width: widget.compact ? 120 : 160, child: AspectRatio(aspectRatio: 16 / 9, child: VideoCover(key: ValueKey('video-cover-${video.id}'), cache: widget.coverCache, video: video)))` followed by `const SizedBox(width: 12)`; with covers on the accent bar uses the cover height (`compact ? 68 : 90`), otherwise its current 58/40; `constraints` min height becomes `widget.showCovers ? 114 : 96`. The title `Text` is wrapped in a `Container(key: ValueKey('video-title-band-${video.id}'), padding: EdgeInsets.symmetric(horizontal: 8, vertical: 3), decoration: BoxDecoration(color: ExpeditusColors.surfaceAlt.withValues(alpha: 0.55), borderRadius: BorderRadius.circular(4)), child: Text(...))` only when `showCovers`; the rest of the row is untouched.

In `home_screen.dart`, `_videoRow` passes `showCovers: state.showCovers` and `coverCache: state.coverCache`, and `_rowHeight` becomes `widget.state.showCovers ? 120 : 112` (make it a getter over `state`, keep the name).

In `test/local_videos_ui_test.dart`, build the state with `coverCache: CoverCache(directoryProvider: () async => Directory(p.join(temp.path, 'covers')), client: MockClient((_) async => http.Response('', 404)))` so rows resolve the placeholder without touching `path_provider`; keep the existing assertions unchanged.

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/video_row_covers_test.dart test/local_videos_ui_test.dart`
Expected: PASS (4 + existing).

- [ ] **Step 5: Commit**

```bash
git add lib/src/ui/video_row.dart lib/src/ui/home_screen.dart test/video_row_covers_test.dart
git commit -m "Show the cover with a title strip in list rows"
```

---

### Task 5: The `Copertine` switch

**Files:**
- Modify: `lib/src/ui/settings_dialog.dart` (Reading section, after `settings-hide-descriptions`), `lib/l10n/app_en.arb`, `app_it.arb`, `app_de.arb`, `app_es.arb`, regenerated `lib/l10n/generated/*`
- Test: `test/localization_test.dart` (extend the existing four-language test)

**Interfaces:**
- Consumes: `AppState.showCovers`, `AppState.setShowCovers` (Task 3).
- Produces: `AppLocalizations.showCovers` and `AppLocalizations.showCoversSubtitle`; switch key `settings-show-covers`.

- [ ] **Step 1: Write the failing test**

Extend the first test in `test/localization_test.dart`:

```dart
expect(it.showCovers, 'Copertine');
expect(en.showCovers, 'Covers');
expect(de.showCovers, 'Vorschaubilder');
expect(es.showCovers, 'Portadas');
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/localization_test.dart`
Expected: FAIL — the getter `showCovers` isn't defined on `AppLocalizations`.

- [ ] **Step 3: Implement**

Add to the ARB files, in the Reading section:

| file | `showCovers` | `showCoversSubtitle` |
|---|---|---|
| en | `Covers` | `Show the video cover in lists. Off keeps a plain text list.` |
| it | `Copertine` | `Mostra la copertina dei video negli elenchi. Spento mantiene solo il testo.` |
| de | `Vorschaubilder` | `Zeigt das Vorschaubild der Videos in den Listen. Aus lässt nur den Text.` |
| es | `Portadas` | `Muestra la portada de los vídeos en las listas. Apagado deja solo el texto.` |

Run `flutter gen-l10n` and commit the regenerated files.

In `settings_dialog.dart`, right after the `settings-hide-descriptions` tile and before the `Divider`:

```dart
SwitchListTile(
  key: const Key('settings-show-covers'),
  contentPadding: EdgeInsets.zero,
  title: Text(l10n.showCovers),
  subtitle: Text(l10n.showCoversSubtitle),
  value: state.showCovers,
  activeThumbColor: ExpeditusColors.accent,
  onChanged: state.setShowCovers,
),
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/localization_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/l10n lib/src/ui/settings_dialog.dart test/localization_test.dart
git commit -m "Add the Covers switch to settings"
```

---

### Task 6: Cast overlay uses the cache

**Files:**
- Modify: `lib/src/ui/cast_waiting_cover.dart`, `lib/src/ui/player_page.dart:1115`
- Test: `test/cast_waiting_cover_test.dart`

**Interfaces:**
- Consumes: `VideoCover` (Task 2), `AppState.coverCache` (Task 3).
- Produces: `CastWaitingCover` gains `required CoverCache cache`; the 16:9 poster becomes `VideoCover(cache: cache, video: video, radius: 0)` inside the existing `ClipRRect` + `AspectRatio`, keeping the scrim and the play button stacked above it.

- [ ] **Step 1: Write the failing test**

In `test/cast_waiting_cover_test.dart`, replace `expect(find.byType(Image), findsOneWidget)` with `expect(find.byType(VideoCover), findsOneWidget)` and `expect(find.byIcon(Icons.movie_outlined), findsOneWidget)`, and pass `cache: CoverCache(directoryProvider: () async => tempDir, client: MockClient((_) async => http.Response('', 404)))` in `pumpCover`.

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/cast_waiting_cover_test.dart`
Expected: FAIL — `CastWaitingCover` has no `cache` parameter.

- [ ] **Step 3: Implement**

Add the parameter, swap the `Image.network` block for `VideoCover`, and in `player_page.dart` pass `cache: widget.state.coverCache`.

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/cast_waiting_cover_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/src/ui/cast_waiting_cover.dart lib/src/ui/player_page.dart test/cast_waiting_cover_test.dart
git commit -m "Reuse the cover cache in the cast overlay"
```

---

### Task 7: Goldens, docs, changelog, full verification

**Files:**
- Modify: `test/home_responsive_golden_test.dart` (harness injects the offline cache), `test/goldens/*.png`, `README.md:7` and the feature list, `docs/TECHNICAL.md` (service table + list layout), `CHANGELOG.md`

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Make the golden harness offline**

In `_Harness.create`, build `AppState(db, rss: …, updateChecker: …, coverCache: CoverCache(directoryProvider: () async => Directory(p.join(temp.path, 'covers')), client: MockClient((_) async => http.Response('', 404))))`.

- [ ] **Step 2: Regenerate the goldens**

Run: `flutter test test/home_responsive_golden_test.dart --update-goldens`
Expected: 3 files rewritten under `test/goldens/`, each row showing the placeholder tile and the title band.

- [ ] **Step 3: Inspect the new goldens**

Open `test/goldens/desktop_home.png` and `test/goldens/phone_home_portrait.png`; check the cover sits left of the accent bar with a 12dp gap, the title band hugs the text, and nothing is clipped at the row edges.

- [ ] **Step 4: Update the docs**

`README.md:7` drops "no thumbnails in the feed" and the feature list gains: covers in every list, cached on disk, `Copertine` in settings turns them off. `docs/TECHNICAL.md` adds `lib/src/services/cover_cache.dart` and `lib/src/ui/video_cover.dart` to the file table and a short paragraph: download once, `ApplicationSupport/covers`, 200-file cap, placeholder offline, no `Image.network`. `CHANGELOG.md` gets a `## 2.6.0` / `### Added` entry describing covers, the title strip and the setting.

- [ ] **Step 5: Full verification**

```bash
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

Expected: format reports no changes, analyze reports no issues, the whole suite passes.

- [ ] **Step 6: Commit**

```bash
git add test/home_responsive_golden_test.dart test/goldens README.md docs/TECHNICAL.md CHANGELOG.md
git commit -m "Document video covers and refresh the layout goldens"
```
