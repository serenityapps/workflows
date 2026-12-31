# serenityapps/workflows

Reusable GitHub Actions workflows shared by every serenityapps app and the `kit` repo.
Apps call them by commit SHA, never by branch or tag.

| Workflow | What it does |
| --- | --- |
| `ci.yml` | Format, analyze, tests with coverage and the coverage gate, `serenity_tool check` and `policy` (head kit, then the base branch's kit with its own tool). `kind: app` for an app: the kit ancestry step runs first, before `pub get`, with bash, git and yq only (apps not on kit yet skip the kit steps with a notice). `kind: kit` for the kit workspace: tests the members `serenity_tool each --changed` selects on PRs, every member on `main`. |
| `build-ios.yml` | iOS build without signing. |
| `build-android.yml` | Builds release APKs (one per ABI, Gradle on Java 21), checks them and uploads them as a run artifact. With `sign: throwaway` the APKs are signed with a key generated in the job and thrown away after it. Checks, each failing closed: forbidden native dependencies (`./gradlew :app:dependencies --configuration releaseRuntimeClasspath` against the union of the head's and the base's kit `policy.yaml forbidden_native.android`; the modules `forbidden_native.allowed_via` names pass only inside the `com.android.billingclient:billing` subtree, only in apps whose `pubspec.lock` has `serenity_billing`, and only when both the base and the head kit list them: kit ADR 0008, maintainer 2026-12-27); permissions (`aapt2 dump permissions` equals the `<uses-permission>` set that `serenity_tool sync` writes into the app manifest); exported components (only MainActivity, Quick Settings tiles, AppWidgetProviders, and receivers guarded by `android.permission.DUMP`); size budget (`serenity.yaml size_budget_kb.apk_arm64`, skipped with a notice while unset). `tests/build-android/` runs the same step scripts against fixtures. |
| `test-release.yml` | Puts the APKs from `build-android.yml` on the caller's `test-build` pre-release, with their SHA-256 in the notes. For testing only; never a store build. |
| `integration-test.yml` | Runs the app's `integration_test/*_test.dart` on an Android emulator (API 34, `google_apis`) with `flutter drive`, once per locale (serenity.yaml `locales` plus the pseudo-locales `en-XA ar-XB`), passing `--dart-define=SERENITY_LOCALE=<tag>`; `binding.takeScreenshot('<name>')` lands in the `integration-screenshots` artifact as `<locale>/<name>.png`. `system-events: true` adds the two-phase run with host-side broadcasts as root; `ios-simulator: true` repeats the run on an iOS simulator. Apps with no `integration_test/` pass with a notice. |
| `publish-play.yml` | Builds the app bundle, signs it with the upload key and uploads it to a Google Play testing track (`internal`, `alpha` or `beta`; never production). Runs in the caller's `release` environment (main only, maintainer approval) and reads its secrets there; passes with a notice when they're missing. See "Publishing to Google Play" below. |
| `release.yml`, `publish-appstore.yml`, `lint-workflows.yml` | Stubs with their final inputs, so callers are valid now; each prints "not built yet" and passes until its plan item lands. |

Flutter comes from `environment.flutter` (an exact version) in the caller's `pubspec.yaml`.

Plans and the full list of workflows to come: `serenityapps/roadmap`, `specs/PLATFORM.md` §4.

Apache-2.0.

## Publishing to Google Play

`publish-play.yml` reads these secrets from the app repo's `release` environment (never org- or repo-level copies;
callers pass none):

| Secret | Value | Set it with |
| --- | --- | --- |
| `UPLOAD_KEYSTORE` | the upload keystore, base64 on one line | `base64 < upload.jks \| tr -d '\n' \| gh secret set UPLOAD_KEYSTORE --env release --repo serenityapps/<repo>` |
| `UPLOAD_KEYSTORE_PASSWORD` | the keystore's password | `gh secret set UPLOAD_KEYSTORE_PASSWORD --env release --repo serenityapps/<repo>` (prompts) |
| `UPLOAD_KEY_ALIAS` | the key's alias, `upload` | `gh secret set UPLOAD_KEY_ALIAS --env release --repo serenityapps/<repo>` |
| `UPLOAD_KEY_PASSWORD` | the key's password; for a keystore made by today's `keytool` (PKCS12) it is the keystore's password | `gh secret set UPLOAD_KEY_PASSWORD --env release --repo serenityapps/<repo>` |
| `PLAY_SERVICE_ACCOUNT_JSON` | the service account's JSON key file, unchanged | `gh secret set PLAY_SERVICE_ACCOUNT_JSON --env release --repo serenityapps/<repo> < play-sa.json` |

Run it with `gh workflow run app --repo serenityapps/<repo> -f publish=play-internal` and approve the run in the
repo's Actions tab. What happens:

- **App never uploaded before:** Google's API refuses it, so the run fails on purpose and keeps the signed bundle as
  the `play-first-upload` artifact (3 days). Download it from the run page and upload it once by hand: Play Console →
  the app → Testing → Internal testing → Create new release. Later versions go through the workflow.
- **App still a draft in Play Console:** the release goes up as a draft; roll it out in Play Console.
- **Otherwise:** the bundle is on the track. Production stays a click in Play Console (promote the release).

The service account needs release rights for testing tracks only (PLATFORM §3.6). `tests/publish-play/run.sh` checks
the signing and upload steps offline against a mock API.
