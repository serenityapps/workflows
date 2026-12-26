#!/usr/bin/env bash
# Runs the forbidden-native step of build-android.yml on a real `flutter create` app (PLT-16a done-when): the real
# Gradle output passes, then the same app with com.google.firebase:firebase-analytics in its classpath fails.
# Usage: tests/build-android/gradle.sh <flutter app dir>   (Flutter, Java 17, the Android SDK and mikefarah yq v4)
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

cat >> "$app/android/app/build.gradle.kts" <<'KTS'

dependencies {
    implementation("com.google.firebase:firebase-analytics:22.1.2")
}
KTS
echo "::group::with firebase-analytics (expect fail)"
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
