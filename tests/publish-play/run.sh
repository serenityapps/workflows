#!/usr/bin/env bash
# Runs the steps of publish-play.yml (PLT-16e) offline: the gate (main only, version changed or forced, secrets
# present) on a two-commit fixture repo; signing (a debug-signed fixture bundle re-signed with a test upload key: one
# signer, not the debug key); the internal upload against mock_play.py, which checks the JWT's signature and claims,
# for a released app (completed), an app still in draft (retried as a draft) and an app that has never had a bundle
# (first_upload=true, fails); and the production promotion (no upload, same version code; draft retry).
# Usage: tests/publish-play/run.sh   (Java's keytool and jarsigner, zip, openssl, jq, curl, python3, mikefarah yq v4)
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
wf="$root/.github/workflows/publish-play.yml"
work="$(mktemp -d)"
trap 'kill "${mock:-}" 2>/dev/null || true; rm -rf "$work"' EXIT
export RUNNER_TEMP="$work/tmp" GITHUB_STEP_SUMMARY="$work/summary.md" GITHUB_OUTPUT="$work/output"
mkdir -p "$RUNNER_TEMP"
step() { yq -r ".jobs.$1.steps[] | select(.id == \"$2\") | .run" "$wf"; }
step internal gate > "$work/gate.sh"
step internal sign > "$work/sign.sh"
step internal upload > "$work/upload.sh"
step production promote > "$work/promote.sh"
fail() { echo "FAIL: $*"; exit 1; }


echo "::group::gate"
repo="$work/repo"
mkdir -p "$repo" && git -C "$repo" init -q
printf 'name: fixture\nversion: 1.0.0+1000000\n' > "$repo/pubspec.yaml"
git -C "$repo" add . && git -C "$repo" -c user.name=t -c user.email=t@t commit -q -m one
v1="$(git -C "$repo" rev-parse HEAD)"
printf 'name: fixture\nversion: 1.0.1+1000100\n' > "$repo/pubspec.yaml"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q -am two
v2="$(git -C "$repo" rev-parse HEAD)"
gate() { # gate <ref> <before> <force> <has keystore> <has play>; prints ready=..., returns the step's exit code
  local rc=0
  : > "$GITHUB_OUTPUT"
  (cd "$repo" && REF="$1" BEFORE="$2" FORCE="$3" HAS_KEYSTORE="$4" HAS_PLAY="$5" bash -e "$work/gate.sh") \
    > /dev/null 2>&1 || rc=$?
  grep '^ready=' "$GITHUB_OUTPUT" || true
  return "$rc"
}
[ "$(gate refs/heads/main "$v1" false true true)" = ready=true ] || fail "gate: version bump not published"
[ "$(gate refs/heads/main "$v2" false true true)" = ready=false ] || fail "gate: unchanged version published"
[ "$(gate refs/heads/main "$v2" true true true)" = ready=true ] || fail "gate: force ignored"
[ "$(gate refs/heads/main 0000000000000000000000000000000000000000 false true true)" = ready=true ] || fail "gate: new branch"
[ "$(gate refs/heads/main "$v1" false false true)" = ready=false ] || fail "gate: published without the keystore"
[ "$(gate refs/heads/main "$v1" false true false)" = ready=false ] || fail "gate: published without the service account"
if gate refs/heads/feature "$v1" true true true; then fail "gate: ran off main"; fi
echo "::endgroup::"

# Fixture app tree: a bundle signed with a debug-style key, and the applicationId the upload step reads.
app="$work/app"
mkdir -p "$app/build/app/outputs/bundle/release" "$app/android/app" "$work/aab/base/manifest"
printf 'android {\n    defaultConfig {\n        applicationId = "org.example.fixture"\n    }\n}\n' > "$app/android/app/build.gradle.kts"
echo fixture > "$work/aab/base/manifest/AndroidManifest.xml"
(cd "$work/aab" && zip -q -r "$app/build/app/outputs/bundle/release/app-release.aab" .)
keytool -genkeypair -noprompt -keystore "$work/debug.jks" -alias androiddebugkey -keyalg RSA -keysize 2048 \
  -validity 1 -storepass android -keypass android -dname "CN=Android Debug,O=Android,C=US" 2> /dev/null
jarsigner -keystore "$work/debug.jks" -storepass android -keypass android \
  "$app/build/app/outputs/bundle/release/app-release.aab" androiddebugkey > /dev/null
keytool -printcert -jarfile "$app/build/app/outputs/bundle/release/app-release.aab" | grep -q 'CN=Android Debug' \
  || fail "fixture bundle is not debug-signed"

echo "::group::sign"
keytool -genkeypair -noprompt -keystore "$work/upload.jks" -alias upload -keyalg RSA -keysize 3072 -validity 1 \
  -storepass upl0ad-pass -keypass upl0ad-pass -dname "CN=serenityapps upload (test)" 2> /dev/null
: > "$GITHUB_OUTPUT"
(cd "$app" && UPLOAD_KEYSTORE="$(base64 -w0 < "$work/upload.jks")" UPLOAD_KEYSTORE_PASSWORD=upl0ad-pass \
  UPLOAD_KEY_ALIAS=upload UPLOAD_KEY_PASSWORD=upl0ad-pass AAB=build/app/outputs/bundle/release/app-release.aab \
  bash -e "$work/sign.sh")
certs="$(keytool -printcert -jarfile "$app/build/app/outputs/bundle/release/app-release.aab")"
grep -q 'CN=serenityapps upload (test)' <<< "$certs" || fail "not signed with the upload key"
! grep -q 'CN=Android Debug' <<< "$certs" || fail "debug signature kept"
[ "$(grep -c '^Signer #' <<< "$certs")" -eq 1 ] || fail "more than one signer"
[ ! -e "$RUNNER_TEMP/upload.jks" ] || fail "keystore left on disk"
grep -q '^aab=build/app/outputs/bundle/release/app-release.aab$' "$GITHUB_OUTPUT" || fail "no aab output"
grep -q 'upload key SHA256:' "$GITHUB_STEP_SUMMARY" || fail "no fingerprint in the summary"
jarsigner -verify "$app/build/app/outputs/bundle/release/app-release.aab" > /dev/null || fail "jarsigner -verify"
echo "::endgroup::"

# Service account JSON with a fresh key, as Google writes it.
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$work/sa.pem" 2> /dev/null
openssl pkey -in "$work/sa.pem" -pubout -out "$work/sa.pub"
sa_json="$(jq -n --rawfile k "$work/sa.pem" \
  '{type: "service_account", client_email: "ci@example.iam.gserviceaccount.com", private_key: $k}')"

port=18451
run_case() { # run_case <scenario> <expected exit> [script, default upload]
  local scenario="$1" expect_rc="$2" script="${3:-upload}" rc=0
  kill "${mock:-}" 2>/dev/null || true
  scenario_log="$work/log.$scenario.$script"; : > "$scenario_log"; : > "$GITHUB_OUTPUT"
  python3 "$root/tests/publish-play/mock_play.py" "$port" "$scenario" "$work/sa.pub" "$scenario_log" &
  mock=$!
  for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.1; done
  local track=internal; [ "$script" = promote ] && track=production
  (cd "$app" && TRACK="$track" VERSION_CODE=1000000 PLAY_SERVICE_ACCOUNT_JSON="$sa_json" \
    AAB=build/app/outputs/bundle/release/app-release.aab \
    PLAY_API="http://127.0.0.1:$port" PLAY_TOKEN_URL="http://127.0.0.1:$port/token" \
    bash -e "$work/$script.sh") > "$work/out.$scenario" 2>&1 || rc=$?
  cat "$work/out.$scenario"
  [ "$rc" -eq "$expect_rc" ] || fail "$scenario: exit $rc, expected $expect_rc"
  grep -q 'POST /token valid-jwt' "$scenario_log" || fail "$scenario: JWT not accepted"
  [ ! -e "$RUNNER_TEMP/play-sa.pem" ] || fail "$scenario: service account key left on disk"
  ! grep -v '^::add-mask::' "$work/out.$scenario" | grep -q 'BEGIN PRIVATE KEY\|mock-token' || fail "$scenario: secret printed"
}

echo "::group::upload, released app"
run_case ok 0
grep -q 'PUT .*/tracks/internal 1000000 completed internal' "$work/log.ok.upload" || fail "ok: no completed release"
grep -q '^version-code=1000000$' "$GITHUB_OUTPUT" || fail "ok: no version-code output"
grep -q 'POST .*:commit completed' "$work/log.ok.upload" || fail "ok: no commit"
echo "::endgroup::"

echo "::group::upload, draft app"
run_case draft 0
[ "$(grep -c 'POST .*/bundles' "$work/log.draft.upload")" -eq 2 ] || fail "draft: expected two uploads"
grep -q 'POST .*:commit draft' "$work/log.draft.upload" || fail "draft: no draft commit"
grep -q 'still a draft' "$work/out.draft" || fail "draft: no notice"
echo "::endgroup::"

echo "::group::upload, app with no bundle yet"
run_case new 1
grep -q '^first_upload=true$' "$GITHUB_OUTPUT" || fail "new: no first_upload output"
! grep -q '^version-code=' "$GITHUB_OUTPUT" || fail "new: version-code set, production would run"
! grep -q 'bundles' "$work/log.new.upload" || fail "new: uploaded anyway"
echo "::endgroup::"

echo "::group::promote to production, released app"
run_case ok 0 promote
grep -q 'PUT .*/tracks/production 1000000 completed production' "$work/log.ok.promote" || fail "promote: no production release"
! grep -q 'bundles' "$work/log.ok.promote" || fail "promote: uploaded a bundle"
grep -q 'POST .*:commit completed' "$work/log.ok.promote" || fail "promote: no commit"
echo "::endgroup::"

echo "::group::promote to production, draft app"
run_case draft 0 promote
grep -q 'POST .*:commit draft' "$work/log.draft.promote" || fail "promote draft: no draft commit"
echo "::endgroup::"

echo "::group::promote without the service account"
rc=0; (cd "$app" && TRACK=production VERSION_CODE=1000000 PLAY_SERVICE_ACCOUNT_JSON='' bash -e "$work/promote.sh") \
  > /dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] || fail "promote: passed without the service account"
echo "::endgroup::"

echo "publish-play: all cases passed"
