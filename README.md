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
| `publish-play.yml` | The Google Play release: when a push to main changes `pubspec.yaml` `version:`, builds the app bundle, signs it with the upload key and puts it on the internal track (environment `release-test`, no approval); then promotes the same version code to production once the maintainer approves (environment `release`). See "Publishing to Google Play" below. |
| `release.yml`, `publish-appstore.yml`, `lint-workflows.yml` | Stubs with their final inputs, so callers are valid now; each prints "not built yet" and passes until its plan item lands. |

Flutter comes from `environment.flutter` (an exact version) in the caller's `pubspec.yaml`.

Plans and the full list of workflows to come: `serenityapps/roadmap`, `specs/PLATFORM.md` §4.

Apache-2.0.

## Publishing to Google Play

The maintainer's flow (2026-12-31): bump `version:` in the app's `pubspec.yaml` and merge. The app's run then

1. uploads the signed bundle to the **internal** track without asking (environment `release-test`, main only); the
   maintainer installs it from Play on his phone and tests it;
2. waits on the **production** job (environment `release`, main only, the maintainer as required reviewer). Approving
   it in the run's page promotes that same version code to production; rejecting it (or leaving it 30 days) stops
   there. Nothing is uploaded twice.

A manual run, `gh workflow run app --repo serenityapps/<repo> -f publish=play-internal`, uploads even without a version
change (`force`); the version code must still be new to Play.

Secrets (set by `scripts/create-repos.sh` in the roadmap repo from `upload.jks`, `.env` and `play-sa.json` in that
folder; never org- or repo-level copies; callers pass none):

| Environment | Secrets |
| --- | --- |
| `release-test` | `UPLOAD_KEYSTORE` (the keystore, base64 on one line), `UPLOAD_KEYSTORE_PASSWORD`, `UPLOAD_KEY_ALIAS` (`upload`), `UPLOAD_KEY_PASSWORD` (the keystore password for a PKCS12 keystore), `PLAY_SERVICE_ACCOUNT_JSON` |
| `release` | `PLAY_SERVICE_ACCOUNT_JSON` only: promotion uploads nothing, so the upload key never reaches it |

Special cases:

- **App never uploaded before:** Google's API refuses it, so the internal job fails on purpose and keeps the signed
  bundle as the `play-first-upload` artifact (3 days). Download it from the run page and upload it once by hand: Play
  Console → the app → Testing → Internal testing → Create new release. Later versions go through the workflow.
- **App still a draft in Play Console:** each release goes up as a draft; finish it in Play Console.

The service account needs release rights for testing tracks and production. `tests/publish-play/run.sh` checks the
gate, signing, upload and promotion steps offline against a mock API.
