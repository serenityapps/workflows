#!/usr/bin/env bash
# Runs the check steps of .github/workflows/build-android.yml against fixtures (PLT-16a done-when, SEC-32, SEC-34).
# The step scripts are read from the workflow itself with yq, so these tests exercise the code CI runs.
# Needs bash, git, python3 and mikefarah yq v4. Usage: tests/build-android/run.sh
set -euo pipefail
shopt -s inherit_errexit

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
wf="$root/.github/workflows/build-android.yml"
fx="$root/tests/build-android/fixtures"
work="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
export RUNNER_TEMP="$work/runner-temp"
failures=0

step() { yq ".jobs.build.steps[] | select(.id == \"$1\") | .run" "$wf"; }
step native-grep > "$work/native-grep.sh"
step forbidden > "$work/forbidden.sh"
step manifest > "$work/manifest.py"
step size > "$work/size.sh"
for s in native-grep.sh forbidden.sh manifest.py size.sh; do
  [ -s "$work/$s" ] || { echo "step script $s not found in $wf"; exit 1; }
done

# expect <pass|fail> <name> <command...>: runs the command in a subshell and checks its exit status.
expect() {
  local want="$1" name="$2" rc=0
  shift 2
  ( "$@" ) > "$work/out.txt" 2>&1 || rc=$?
  if { [ "$want" = pass ] && [ "$rc" -eq 0 ]; } || { [ "$want" = fail ] && [ "$rc" -ne 0 ]; }; then
    echo "ok   $name ($want)"
  else
    echo "FAIL $name: wanted $want, exit $rc"
    sed 's/^/     | /' "$work/out.txt"
    failures=$((failures + 1))
  fi
}
# Output of the last expect must contain $1.
says() {
  if grep -qF -- "$1" "$work/out.txt"; then echo "ok   ...says '$1'"; else
    echo "FAIL ...expected output to contain '$1'"; sed 's/^/     | /' "$work/out.txt"; failures=$((failures + 1)); fi
}

# --- forbidden-native grep -------------------------------------------------------------------------------------
native() { # native <gradle output fixture> <exit code> [billing]: billing writes the fixture's allowed_via list
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP" "$work/android"
  yq '.forbidden_native.android[]' "$fx/policy.yaml" > "$RUNNER_TEMP/forbidden-android.txt"
  if [ "${3:-}" = billing ]; then
    yq '.forbidden_native.allowed_via[] | .parent as $p | .android[] | $p + " " + .' "$fx/policy.yaml" \
      > "$RUNNER_TEMP/forbidden-android-allowed.txt"
  fi
  cp "$fx/gradle/fake-gradlew" "$work/android/gradlew"
  cd "$work/android" && FAKE_OUTPUT="$1" FAKE_RC="$2" bash -e "$work/native-grep.sh"
}
expect pass "clean classpath (billing and play:review allowed)" native "$fx/gradle/clean.txt" 0
expect fail "com.google.android.gms in the classpath" native "$fx/gradle/gms.txt" 0
says "forbidden native dependency com.google.android.gms:play-services-base"
expect fail "com.google.android.play:core in the classpath" native "$fx/gradle/playcore.txt" 0
says "com.google.android.play:core"
# Play Billing exception (maintainer 2026-12-27, kit ADR 0008): real units tree with Play Billing Library 9.1.0.
expect pass "billing app: datatransport, firebase-encoders and gms only under com.android.billingclient:billing" \
  native "$fx/gradle/billing.txt" 0 billing
says "com.google.android.gms:play-services-places-placereport"
says "outside an allowed_via subtree"
expect fail "same billing tree in an app without serenity_billing (no allowed list)" native "$fx/gradle/billing.txt" 0
says "forbidden native dependency com.google.android.datatransport:transport-runtime"
says "forbidden native dependency com.google.firebase:firebase-encoders-proto"
says "forbidden native dependency com.google.android.gms:play-services-location"
expect fail "billing app: play-services-location also added outside the billing subtree" \
  native "$fx/gradle/billing-gms-elsewhere.txt" 0 billing
says "forbidden native dependency com.google.android.gms:play-services-location (forbidden_native.android: com.google.android.gms; forbidden_native.allowed_via lets it in only under com.android.billingclient:billing"
says "forbidden native dependency com.google.android.gms:play-services-basement"
expect fail "billing app: a (*) repeat of an allowed module outside the billing subtree" \
  native "$fx/gradle/billing-repeat-elsewhere.txt" 0 billing
says "forbidden native dependency com.google.android.gms:play-services-tasks"
expect fail "billing app: firebase-analytics elsewhere (and the gms module it brings)" \
  native "$fx/gradle/billing-firebase-analytics.txt" 0 billing
says "forbidden native dependency com.google.firebase:firebase-analytics (forbidden_native.android: com.google.firebase)"
says "forbidden native dependency com.google.android.gms:play-services-measurement (forbidden_native.android: com.google.android.gms)"
says "forbidden native dependency com.google.firebase:firebase-encoders (forbidden_native.android: com.google.firebase; forbidden_native.allowed_via"
expect fail "billing app: a forbidden module the exception doesn't name, inside the billing subtree" \
  native "$fx/gradle/billing-new-module.txt" 0 billing
says "forbidden native dependency com.google.android.gms:play-services-ads-identifier"
expect fail "billing app: com.google.android.play:core is never excepted" native "$fx/gradle/playcore.txt" 0 billing
says "com.google.android.play:core"
expect fail "gradlew exits non-zero (fails closed)" native "$fx/gradle/clean.txt" 1
says "gradlew exited 1"
expect fail "no releaseRuntimeClasspath tree (fails closed)" native "$fx/gradle/notree.txt" 0
says "no releaseRuntimeClasspath tree"
no_list() {
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP" "$work/android"
  cp "$fx/gradle/fake-gradlew" "$work/android/gradlew"
  cd "$work/android" && FAKE_OUTPUT="$fx/gradle/clean.txt" bash -e "$work/native-grep.sh"
}
expect fail "no forbidden list (fails closed)" no_list

# --- base ∪ head ------------------------------------------------------------------------------------------------
git_q() { git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main -c advice.detachedHead=false "$@"; }
dropped_policy() { yq '.forbidden_native.android |= map(select(. != "com.google.android.gms"))' "$fx/policy.yaml"; }

# Kit PR: the head drops com.google.android.gms from forbidden_native and adds a GMS artifact.
kit_repo="$work/kit-pr"
git_q init -q "$work/kit-origin" && cp "$fx/policy.yaml" "$work/kit-origin/policy.yaml"
echo "platform: 0.0.0" > "$work/kit-origin/platform.yaml"
git_q -C "$work/kit-origin" add . && git_q -C "$work/kit-origin" commit -qm base
git_q clone -q "$work/kit-origin" "$kit_repo"
git_q -C "$kit_repo" checkout -qb drop-gms
dropped_policy > "$kit_repo/policy.yaml"
git_q -C "$kit_repo" commit -qam "drop gms"
mkdir -p "$kit_repo/catalog"
kit_pr() { # kit_pr <event>
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP"
  cd "$kit_repo/catalog" && GITHUB_WORKSPACE="$kit_repo" EVENT="$1" BASE_REF=main bash -e "$work/forbidden.sh"
  mkdir -p "$kit_repo/catalog/android" && cp "$fx/gradle/fake-gradlew" "$kit_repo/catalog/android/gradlew"
  cd "$kit_repo/catalog/android" && FAKE_OUTPUT="$fx/gradle/gms.txt" bash -e "$work/native-grep.sh"
}
expect fail "kit PR dropping com.google.android.gms and adding GMS (base ∪ head)" kit_pr pull_request
says "com.google.android.gms:play-services-base"
expect pass "same tree judged by the head list alone (shows the union is what catches it)" kit_pr push

# App PR: base pins kit commit A (gms forbidden), head pins kit commit B (gms dropped); kit fetched from KIT_URL.
fake_kit="$work/fake-kit"
git_q init -q "$fake_kit" && cp "$fx/policy.yaml" "$fake_kit/policy.yaml"
git_q -C "$fake_kit" add . && git_q -C "$fake_kit" commit -qm A
sha_a="$(git -C "$fake_kit" rev-parse HEAD)"
dropped_policy > "$fake_kit/policy.yaml" && git_q -C "$fake_kit" commit -qam B
sha_b="$(git -C "$fake_kit" rev-parse HEAD)"
pubspec() {
  printf 'name: app\ndependencies:\n  serenity_core:\n    git:\n      url: https://github.com/serenityapps/kit\n      ref: %s\n      path: packages/serenity_core\n' "$1"
}
git_q init -q "$work/app-origin" && pubspec "$sha_a" > "$work/app-origin/pubspec.yaml"
git_q -C "$work/app-origin" add . && git_q -C "$work/app-origin" commit -qm base
git_q clone -q "$work/app-origin" "$work/app-pr"
git_q -C "$work/app-pr" checkout -qb bump && pubspec "$sha_b" > "$work/app-pr/pubspec.yaml"
git_q -C "$work/app-pr" commit -qam bump
app_pr() { # app_pr <event> <count of com.google.android.gms lines expected>
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP"
  cd "$work/app-pr" && GITHUB_WORKSPACE="$work/app-pr" KIT_URL="$fake_kit" EVENT="$1" BASE_REF=main bash -e "$work/forbidden.sh"
  [ "$(grep -cx 'com.google.android.gms' "$RUNNER_TEMP/forbidden-android.txt" || true)" = "$2" ]
}
expect pass "app PR: the base kit's com.google.android.gms stays in the list" app_pr pull_request 1
expect pass "app push: the head kit's list alone (no base) has no com.google.android.gms" app_pr push 0
# --- forbidden_native.allowed_via: base ∩ head, only for serenity_billing apps, fails closed -----------------------
bkit="$work/billing-kit"
git_q init -q "$bkit"
yq 'del(.forbidden_native.allowed_via)' "$fx/policy.yaml" > "$bkit/policy.yaml"
git_q -C "$bkit" add . && git_q -C "$bkit" commit -qm none && sha_none="$(git -C "$bkit" rev-parse HEAD)"
cp "$fx/policy.yaml" "$bkit/policy.yaml" && git_q -C "$bkit" commit -qam billing && sha_billing="$(git -C "$bkit" rev-parse HEAD)"
yq '.forbidden_native.allowed_via[0].parent = "com.example:tracker"' "$fx/policy.yaml" > "$bkit/policy.yaml"
git_q -C "$bkit" commit -qam parent && sha_parent="$(git -C "$bkit" rev-parse HEAD)"
yq '.forbidden_native.allowed_via[0].android += ["com.google.android.gms"]' "$fx/policy.yaml" > "$bkit/policy.yaml"
git_q -C "$bkit" commit -qam group && sha_group="$(git -C "$bkit" rev-parse HEAD)"
yq '.forbidden_native.allowed_via[0].requires = "serenity_core"' "$fx/policy.yaml" > "$bkit/policy.yaml"
git_q -C "$bkit" commit -qam requires && sha_requires="$(git -C "$bkit" rev-parse HEAD)"
allowed_app() { # allowed_app <event> <base kit sha> <head kit sha> <billing|plain> <allowed modules expected>
  local dir="$work/allowed-$RANDOM"
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP"
  git_q init -q "$dir-origin" && pubspec "$2" > "$dir-origin/pubspec.yaml"
  git_q -C "$dir-origin" add . && git_q -C "$dir-origin" commit -qm base
  git_q clone -q "$dir-origin" "$dir" && git_q -C "$dir" checkout -qb head && pubspec "$3" > "$dir/pubspec.yaml"
  printf 'packages:\n  serenity_core: {source: git, version: "0.3.0"}\n' > "$dir/pubspec.lock"
  if [ "$4" = billing ]; then printf '  serenity_billing: {source: git, version: "0.3.0"}\n' >> "$dir/pubspec.lock"; fi
  git_q -C "$dir" add . && git_q -C "$dir" commit -qm head
  cd "$dir" && GITHUB_WORKSPACE="$dir" KIT_URL="$bkit" EVENT="$1" BASE_REF=main bash -e "$work/forbidden.sh" || return 1
  [ "$(grep -c . "$RUNNER_TEMP/forbidden-android-allowed.txt" || true)" = "$5" ]
  if [ "$5" != 0 ]; then
    [ "$(awk '{print $1}' "$RUNNER_TEMP/forbidden-android-allowed.txt" | sort -u)" = com.android.billingclient:billing ]
  fi
}
expect pass "billing app, exception in base and head: 11 modules allowed under billing" \
  allowed_app pull_request "$sha_billing" "$sha_billing" billing 11
says "allowed only under com.android.billingclient:billing (serenity_billing app, 11 modules)"
expect pass "billing app, exception only in the head kit: none allowed (base ∩ head)" \
  allowed_app pull_request "$sha_none" "$sha_billing" billing 0
says "allowed_via entries only the head adds don't apply to this PR"
expect pass "billing app on push (head alone): 11 modules" allowed_app push "$sha_none" "$sha_billing" billing 11
expect pass "app without serenity_billing in pubspec.lock: none allowed" \
  allowed_app pull_request "$sha_billing" "$sha_billing" plain 0
says "doesn't apply to this app"
expect fail "allowed_via with another parent (fails closed)" allowed_app push "$sha_none" "$sha_parent" billing 0
says "only parent com.android.billingclient:billing with requires serenity_billing is supported"
expect fail "allowed_via with another opt-in package (fails closed)" allowed_app push "$sha_none" "$sha_requires" billing 0
expect fail "allowed_via naming a whole group (fails closed)" allowed_app push "$sha_none" "$sha_group" billing 0
says "exceptions name modules, never whole groups"
expect fail "a bad allowed_via in the base kit fails too" allowed_app pull_request "$sha_parent" "$sha_billing" billing 0
kit_allowed() { # kit_allowed <event>: kit PR that adds allowed_via; base ∩ head leaves nothing on the PR
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP"
  local repo="$work/kit-allowed"
  rm -rf "$repo" "$repo-origin" && git_q init -q "$repo-origin"
  yq 'del(.forbidden_native.allowed_via)' "$fx/policy.yaml" > "$repo-origin/policy.yaml"
  echo "platform: 0.0.0" > "$repo-origin/platform.yaml"
  git_q -C "$repo-origin" add . && git_q -C "$repo-origin" commit -qm base
  git_q clone -q "$repo-origin" "$repo" && git_q -C "$repo" checkout -qb add && cp "$fx/policy.yaml" "$repo/policy.yaml"
  git_q -C "$repo" commit -qam add && mkdir -p "$repo/catalog"
  printf 'packages:\n  serenity_billing: {source: path, version: "0.3.0"}\n' > "$repo/catalog/pubspec.lock"
  cd "$repo/catalog" && GITHUB_WORKSPACE="$repo" EVENT="$1" BASE_REF=main bash -e "$work/forbidden.sh" || return 1
  wc -l < "$RUNNER_TEMP/forbidden-android-allowed.txt"
}
expect pass "kit PR adding allowed_via: judged without it" kit_allowed pull_request
says "don't apply to this PR"
expect pass "kit main after the merge: the catalog gets it" kit_allowed push
says "serenity_billing app, 11 modules"

no_pin() {
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP" "$work/no-pin"
  printf 'name: app\n' > "$work/no-pin/pubspec.yaml"
  cd "$work/no-pin" && GITHUB_WORKSPACE="$work/no-pin" EVENT=push bash -e "$work/forbidden.sh"
}
expect fail "app without a kit pin (fails closed)" no_pin

# --- permissions and exported components ------------------------------------------------------------------------
manifest() { # manifest <source manifest> <aapt2 permissions> <apkanalyzer manifest>
  rm -rf "$RUNNER_TEMP" && mkdir -p "$RUNNER_TEMP/apks"
  : > "$RUNNER_TEMP/apks/app-arm64-v8a.apk"
  APK_DIR="$RUNNER_TEMP/apks" MANIFEST="$1" FAKE_PERMS="$2" FAKE_MANIFEST="$3" \
    AAPT2="$fx/apk/fake-aapt2" APKANALYZER="$fx/apk/fake-apkanalyzer" python3 "$work/manifest.py"
}
expect pass "units: no permissions, MainActivity and the DUMP-guarded profile receiver" \
  manifest "$fx/manifests/none.xml" "$fx/apk/units.perms" "$fx/apk/units.manifest.xml"
says "exported receiver androidx.profileinstaller.ProfileInstallReceiver"
expect fail "INTERNET added by a plugin" \
  manifest "$fx/manifests/none.xml" "$fx/apk/internet.perms" "$fx/apk/units.manifest.xml"
says "android.permission.INTERNET is in the APK but not in the effective set"
expect pass "derived set with maxSdkVersion and a removed permission" \
  manifest "$fx/manifests/notify.xml" "$fx/apk/notify.perms" "$fx/apk/units.manifest.xml"
expect fail "derived permissions missing from the APK" \
  manifest "$fx/manifests/notify.xml" "$fx/apk/units.perms" "$fx/apk/units.manifest.xml"
says "android.permission.POST_NOTIFICATIONS is in the effective set but not in the APK"
expect fail "an exported plugin receiver (a tile service is allowed)" \
  manifest "$fx/manifests/none.xml" "$fx/apk/units.perms" "$fx/apk/exported-extra.manifest.xml"
says "receiver com.pravera.flutter_foreground_task.service.RebootReceiver is exported"
says "exported service org.serenityapps.units.MagnifierTileService: Quick Settings tile"

# --- size budget ------------------------------------------------------------------------------------------------
size() { # size <serenity.yaml content or -> <kb>
  rm -rf "$work/app" && mkdir -p "$work/app"
  [ "$1" = - ] || printf '%s\n' "$1" > "$work/app/serenity.yaml"
  cd "$work/app" && GITHUB_STEP_SUMMARY=/dev/null KB="$2" bash -e "$work/size.sh"
}
expect pass "no serenity.yaml" size - 14000
expect pass "no budget yet (notice)" size 'kind: app' 14000
says "size check skipped"
expect pass "within budget" size 'size_budget_kb: {apk_arm64: 9000}' 8999
expect fail "over budget" size 'size_budget_kb: {apk_arm64: 9000}' 9001
says "over the 9000 KB budget"

if [ "$failures" -gt 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all build-android check tests passed"
