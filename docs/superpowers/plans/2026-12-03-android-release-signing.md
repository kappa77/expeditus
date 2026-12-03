# Android release signing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Sign every release APK, from CI and from a local build, with one stable key so Android installs updates over the installed app.

**Architecture:** Gradle resolves the release key from `android/key.properties` (local) or from `EXEDITUS_KEYSTORE_*` environment variables (CI) and only falls back to the debug key when neither exists; the release workflow restores the keystore from repository secrets and fails before building if one is missing.

**Tech Stack:** Gradle Kotlin DSL, GitHub Actions, `keytool`.

**Spec:** `docs/superpowers/specs/2026-12-03-android-release-signing-design.md`

## Global Constraints

- No new packages; the repository is public, so no keystore, password or `key.properties` is ever committed (`android/.gitignore` already ignores them).
- Secrets: `EXEDITUS_KEYSTORE_BASE64`, `EXEDITUS_KEYSTORE_PASSWORD`, `EXEDITUS_KEY_ALIAS` (`expeditus`). Key password equals the store password.
- Local key: `C:\Users\RobertoDemozzi\expeditus-signing\keystore.properties` copied to `android\key.properties`.
- Release certificate SHA-256: `20:02:62:17:F3:28:D4:15:37:CD:29:CB:21:2A:AC:D7:86:3B:E7:25:70:6E:6B:10:A8:69:71:0D:89:E6:30:E0`.

## Review Focus

1. CI with a missing or empty secret: the job must fail before `flutter build apk` with the secret name in the error (Task 2, Step 2 shell check).
2. A base64 secret pasted with line breaks: `base64 -d` must still produce the keystore (Task 2, Step 2 uses `base64 -d` on the wrapped copy).
3. Local build with `key.properties` pointing to a missing file: Gradle must fail with its own "keystore not found" error rather than sign with another key (Task 1, Step 6).
4. Local build without any key: release keeps the debug key so `flutter run --release` works (Task 1, Step 7).
5. A phone that has a locally built APK cannot update from a GitHub APK and vice versa: documented, not code (Task 2, Step 4).

---

### Task 1: Gradle release signing configuration

**Files:**
- Modify: `android/app/build.gradle.kts` (top of file and `buildTypes.release`)
- Local, git-ignored: `android/key.properties` (copy of `keystore.properties`)

**Interfaces:**
- Consumes: `storeFile`, `storePassword`, `keyAlias` properties in `android/key.properties`; env `EXEDITUS_KEYSTORE_FILE`, `EXEDITUS_KEYSTORE_PASSWORD`, `EXEDITUS_KEY_ALIAS`.
- Produces: signing configuration named `release`, used by the `release` build type whenever a key source exists.

- [ ] **Step 1: Run the signing report to see the current state**

Run: `cd android && ./gradlew.bat signingReport --console=plain -q | grep -A4 "Variant: release"`
Expected: `Config: debug` (the release build type has no key of its own).

- [ ] **Step 2: Create the local `key.properties`**

Copy `C:\Users\RobertoDemozzi\expeditus-signing\keystore.properties` to `C:\source\personal\expeditus\android\key.properties`. Confirm with `git status --short` that it does not appear (ignored).

- [ ] **Step 3: Implement the key resolution and the release signing configuration**

At the top of `android/app/build.gradle.kts`, after the existing imports, load `rootProject.file("key.properties")` with `java.util.Properties` when it exists and resolve, each falling back to the environment variable:

```kotlin
val releaseStoreFile = keystoreProperties["storeFile"]?.toString() ?: System.getenv("EXEDITUS_KEYSTORE_FILE")
val releaseStorePassword = keystoreProperties["storePassword"]?.toString() ?: System.getenv("EXEDITUS_KEYSTORE_PASSWORD")
val releaseKeyAlias = keystoreProperties["keyAlias"]?.toString() ?: System.getenv("EXEDITUS_KEY_ALIAS")
val hasReleaseKey = releaseStoreFile != null && releaseStorePassword != null && releaseKeyAlias != null
```

Inside `android { signingConfigs { … } }` create `release` only when `hasReleaseKey`, with `storeFile = file(releaseStoreFile)`, `storePassword`, `keyAlias` and `keyPassword = releaseStorePassword`. In `buildTypes`, `release` uses `signingConfigs.getByName("release")` when `hasReleaseKey`, otherwise `"debug"`; replace the TODO comment with two lines saying where the key comes from and why the debug fallback exists.

- [ ] **Step 4: Run the signing report with `key.properties`**

Run: `cd android && ./gradlew.bat signingReport --console=plain -q | grep -A6 "Variant: release"`
Expected: `Config: release` and the SHA-256 from Global Constraints.

- [ ] **Step 5: Run the signing report with the environment variables only**

Run: `mv android/key.properties android/key.properties.off` then `cd android && EXEDITUS_KEYSTORE_FILE=C:/Users/RobertoDemozzi/expeditus-signing/expeditus-release.jks EXEDITUS_KEYSTORE_PASSWORD=<storePassword from keystore.properties> EXEDITUS_KEY_ALIAS=expeditus ./gradlew.bat signingReport --console=plain -q | grep -A6 "Variant: release"`, then move the file back.
Expected: `Config: release` and the same SHA-256.

- [ ] **Step 6: Run the signing report with a broken `key.properties`**

Edit `android/key.properties` to a non-existent `storeFile`, run the Step 1 command.
Expected: Gradle fails with a keystore-not-found error (exit code non-zero), not a report. Restore the correct `storeFile`.

- [ ] **Step 7: Run the signing report without any key**

Move `key.properties` away as in Step 5, run the Step 1 command, move it back.
Expected: `Config: debug`.

- [ ] **Step 8: Commit**

```bash
git add android/app/build.gradle.kts
git commit -m "Sign release builds with a stable key when one is configured"
```

### Task 2: Workflow, docs and changelog

**Files:**
- Modify: `.github/workflows/release.yml` (`build-android-apk` job)
- Modify: `README.md` (Android section, line ~80), `docs/TECHNICAL.md` (line ~423), `CHANGELOG.md`

**Interfaces:**
- Consumes: Task 1 environment variables; secrets `EXEDITUS_KEYSTORE_BASE64`, `EXEDITUS_KEYSTORE_PASSWORD`, `EXEDITUS_KEY_ALIAS`.

- [ ] **Step 1: Add the keystore restore step**

In `build-android-apk`, before `Build Android APK`, add a step `Restore release keystore` with `env` mapping the three secrets to `KEYSTORE_BASE64`, `KEYSTORE_PASSWORD`, `KEY_ALIAS`. Its `run` exits with `::error::…` naming the missing variable when any of the three is empty, then writes `echo "$KEYSTORE_BASE64" | base64 -d > "$RUNNER_TEMP/expeditus-release.jks"`. Add to the `Build Android APK` step an `env` block with `EXEDITUS_KEYSTORE_FILE: ${{ runner.temp }}/expeditus-release.jks`, `EXEDITUS_KEYSTORE_PASSWORD: ${{ secrets.EXEDITUS_KEYSTORE_PASSWORD }}`, `EXEDITUS_KEY_ALIAS: ${{ secrets.EXEDITUS_KEY_ALIAS }}`.

- [ ] **Step 2: Check the shell and the YAML**

Run: `printf 'QUJD\r\nREVG\r\n' | base64 -d` → `ABCDEF` (line breaks tolerated). Run `python -c "import yaml,sys; yaml.safe_load(open('.github/workflows/release.yml'))"` → no error, and `python -c "import yaml; j=yaml.safe_load(open('.github/workflows/release.yml'))['jobs']['build-android-apk']['steps']; print([s['name'] for s in j])"` lists `Restore release keystore` right before `Build Android APK`.

- [ ] **Step 3: Update the docs**

`README.md`: replace "Configure a release signing key before distributing the APK…" with: release APKs are signed with a key kept as repository secrets (`EXEDITUS_KEYSTORE_BASE64`, `EXEDITUS_KEYSTORE_PASSWORD`, `EXEDITUS_KEY_ALIAS`); a local release build reads `android/key.properties` (`storeFile`, `storePassword`, `keyAlias`), otherwise it falls back to the debug key, and an APK built that way cannot update one installed from GitHub Releases or vice versa.
`docs/TECHNICAL.md`: replace the last sentence of the Android build paragraph with the same facts in one or two sentences.
`CHANGELOG.md`: add a `## 2.6.1` section above `## 2.6.0` with `### Changed` and one entry: Android release APKs are signed with a stable key, so an update installs over the installed app without uninstalling and losing data.

- [ ] **Step 4: Verify the APK on CI**

After the secrets exist and the branch is on `main`: run the workflow with `Run workflow` (no tag needed; `publish` only runs on tags), download the `expeditus-android-apk` artifact, and run `keytool -printcert -jarfile app-release.apk | grep SHA256`.
Expected: the SHA-256 from Global Constraints.

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/release.yml README.md docs/TECHNICAL.md CHANGELOG.md
git commit -m "Sign the release APK in CI from repository secrets"
```
