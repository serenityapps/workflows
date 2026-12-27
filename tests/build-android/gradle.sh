#!/usr/bin/env bash
# Runs the forbidden-native step of build-android.yml on a real `flutter create` app (PLT-16a done-when): the real
# Gradle output passes; with Play Billing Library 9.1.0 (what in_app_purchase_android 0.5.5 brings) it passes with the
# fixture policy's allowed_via list (a serenity_billing app, kit ADR 0008) and fails without it; then
# com.google.firebase:firebase-analytics on top fails either way.
# Usage: tests/build-android/gradle.sh <flutter app dir>   (Flutter, Java 21, the Android SDK and mikefarah yq v4)
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="$(cd "$1" && pwd)"
export RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
script="$RUNNER_TEMP/native-grep.sh"
yq '.jobs.build.steps[] | select(.id == "native-grep") | .run' "$root/.github/workflows/build-android.yml" > "$script"
yq '.forbidden_native.android[]' "$root/tests/build-android/fixtures/policy.yaml" > "$RUNNER_TEMP/forbidden-android.txt"

if [ ! -x "$app/android/gradlew" ]; then
  (cd "$app" && flutter build apk --config-only)
fi
[ -x "$app/android/gradlew" ] || { echo "no android/gradlew after flutter build apk --config-only"; exit 1; }

echo "::group::fresh app (expect pass)"
(cd "$app/android" && bash -e "$script")
echo "::endgroup::"

allowed="$RUNNER_TEMP/forbidden-android-allowed.txt"
cat >> "$app/android/app/build.gradle.kts" <<'KTS'

dependencies {
    implementation("com.android.billingclient:billing:9.1.0")
}
KTS
yq '.forbidden_native.allowed_via[] | .parent as $p | .android[] | $p + " " + .' \
  "$root/tests/build-android/fixtures/policy.yaml" > "$allowed"
echo "::group::with Play Billing, serenity_billing app (expect pass)"
(cd "$app/android" && bash -e "$script") | tee "$RUNNER_TEMP/billing.txt"
echo "::endgroup::"
grep -q "com.google.android.datatransport:transport-runtime" "$RUNNER_TEMP/billing.txt"

: > "$allowed"
echo "::group::with Play Billing, app without serenity_billing (expect fail)"
rc=0
(cd "$app/android" && bash -e "$script") > "$RUNNER_TEMP/billing-plain.txt" 2>&1 || rc=$?
sed "s/::error::/(expected) error: /" "$RUNNER_TEMP/billing-plain.txt"
echo "::endgroup::"
if [ "$rc" -eq 0 ]; then
  echo "::error::the forbidden-native step passed Play Billing's subtree without an allowed list"
  exit 1
fi
grep -q "forbidden native dependency com.google.android.datatransport:" "$RUNNER_TEMP/billing-plain.txt"

yq '.forbidden_native.allowed_via[] | .parent as $p | .android[] | $p + " " + .' \
  "$root/tests/build-android/fixtures/policy.yaml" > "$allowed"
cat >> "$app/android/app/build.gradle.kts" <<'KTS'

dependencies {
    implementation("com.google.firebase:firebase-analytics:22.1.2")
}
KTS
echo "::group::with Play Billing and firebase-analytics, serenity_billing app (expect fail)"
rc=0
(cd "$app/android" && bash -e "$script") > "$RUNNER_TEMP/firebase.txt" 2>&1 || rc=$?
sed "s/::error::/(expected) error: /" "$RUNNER_TEMP/firebase.txt"
echo "::endgroup::"
if [ "$rc" -eq 0 ]; then
  echo "::error::the forbidden-native step passed an app with com.google.firebase:firebase-analytics"
  exit 1
fi
grep -q "forbidden native dependency com.google.firebase:firebase-analytics" "$RUNNER_TEMP/firebase.txt"
# GMS arrives transitively through firebase-analytics too.
grep -q "forbidden native dependency com.google.android.gms:" "$RUNNER_TEMP/firebase.txt"
echo "firebase-analytics fixture failed as it should"
