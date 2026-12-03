# Android release signing — design

## Intent

Every release APK is signed with the **debug** key, and GitHub Actions generates
a fresh debug keystore on each run. Android therefore treats every release as a
different author and refuses to install it over the installed app: the user has
to uninstall first and loses the registered channels. One stable release key
makes every update install in place.

## Goals, non-goals, anti-goals

- Goals: release APKs from CI and from local `flutter build apk --release` are
  signed with the same key; CI fails with a clear error when the key is missing.
- Non-goals: Play Store or any store signing, exporting the channels (the user
  chose the signing key over an export feature), Windows code signing.
- Anti-goals: the keystore or its password committed to the public repository or
  shown in a chat; a CI build that silently falls back to the debug key.

## Constraints

- No new packages. The repository is public.
- The keystore lives outside the repository, in
  `C:\Users\RobertoDemozzi\expeditus-signing\`: `expeditus-release.jks`,
  `keystore.properties` (`storeFile`, `storePassword`, `keyAlias=expeditus`),
  the base64 copy for the secret, and `expeditus-signing-backup.zip`, which the
  user keeps on Drive. The key password equals the store password.
- GitHub secrets are added from the web UI (the `gh` CLI is logged in to an
  account without access to the repository): `EXEDITUS_KEYSTORE_BASE64`,
  `EXEDITUS_KEYSTORE_PASSWORD`, `EXEDITUS_KEY_ALIAS`.

## Approaches

- **A. Stable signing key (chosen).** One keystore, stored as repository
  secrets, used by CI and by local builds. Updates install over the installed
  app and nothing is lost, not only the channels. Costs a one-time visit to the
  repository secrets page.
- B. Export the channels to a CSV that the existing Takeout import reads. No
  keys, but a manual step before every update and only the channels survive.
  Rejected by the user.
- C. Keep an automatic copy of the channels in a public folder and offer to
  restore it. No manual step, but it needs a storage permission on Android
  before 10 and more plumbing. Rejected by the user.
- A without secrets (build the APK on the PC, whose debug key is stable) was
  rejected: the GitHub APK would still mismatch.

## Design

- `android/app/build.gradle.kts` reads `android/key.properties` (already
  git-ignored) when it exists, otherwise the `EXEDITUS_KEYSTORE_FILE`,
  `EXEDITUS_KEYSTORE_PASSWORD` and `EXEDITUS_KEY_ALIAS` environment variables,
  and creates a `release` signing configuration only when a key is available.
  Without either source the release build type keeps the debug key, so
  `flutter run --release` and contributor builds keep working.
- The `build-android-apk` job of `.github/workflows/release.yml` decodes
  `EXEDITUS_KEYSTORE_BASE64` into the runner's temp folder and passes the three
  variables to `flutter build apk`. A missing secret fails the job with an
  error message, before any build.
- `README.md` and `docs/TECHNICAL.md` describe where the key lives, the secrets
  and the local `key.properties`; `CHANGELOG.md` records the change.

## The one-time transition

The app installed today is signed with a key that no longer exists. The first
APK signed with the new key still needs one uninstall; from then on updates
install in place. The channels can be re-created from the Google Takeout CSV
through the existing import.

## Left to the builder

The exact Gradle Kotlin DSL, the wording of the workflow error and of the docs,
and where the changelog entry goes.
