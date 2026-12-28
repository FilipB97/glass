#!/bin/sh
# Runs every test suite. Skips the Linux build when Docker isn't running.
#   scripts/test.sh            all suites
#   scripts/test.sh e2e        just the browser end-to-end tests
#   scripts/test.sh mac        the Mac host: Rust, the microphone driver and the now-playing helper
#   scripts/test.sh ios        the iPhone app's unit tests, in a simulator
# GitHub runs the rest on Linux and Windows; mac and ios only run here.
set -eu
cd "$(dirname "$0")/.."
only=${1:-all}
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

if [ "$only" = all ] || [ "$only" = rust ] || [ "$only" = mac ]; then
  step "Rust unit tests"
  # glass-gst (GPU encoding) needs GStreamer's dev files on Linux; without them it's left out.
  if [ "$(uname -s)" = Linux ] && ! pkg-config --exists gstreamer-app-1.0 gstreamer-video-1.0 2>/dev/null; then
    echo "no GStreamer dev files: skipping glass-gst"
    cargo test --workspace --exclude glass-gst
  else
    cargo test --workspace
  fi
fi
if [ "$(uname -s)" = Darwin ] && { [ "$only" = all ] || [ "$only" = mac ]; }; then
  step "Glass Microphone: builds, and loads as an audio plug-in"
  cmake -S native/glass-mic -B target/glass-mic -DCMAKE_BUILD_TYPE=Release >/dev/null
  cmake --build target/glass-mic >/dev/null
  clang++ -std=c++17 native/glass-mic/check.cpp -framework CoreFoundation -framework CoreAudio -o target/glass-mic/check
  target/glass-mic/check target/glass-mic/GlassMicrophone.driver/Contents/MacOS/GlassMicrophone
  step "Now-playing helper: builds, loads into perl, and reports a line"
  mkdir -p target/now-playing
  clang -dynamiclib -fobjc-arc -framework Foundation native/now-playing/now_playing.m -o target/now-playing/check.dylib
  (sleep 3; echo) | /usr/bin/perl -e 'use DynaLoader; my $l = DynaLoader::dl_load_file($ARGV[0]) or die DynaLoader::dl_error(); my $s = DynaLoader::dl_find_symbol($l, "glass_now_playing") or die "no symbol"; DynaLoader::dl_install_xsub("main::run", $s); run();' "$PWD/target/now-playing/check.dylib" | head -1 | grep -q artworkId
fi
if [ "$(uname -s)" = Darwin ] && { [ "$only" = all ] || [ "$only" = ios ]; }; then
  step "iPhone app (simulator)"
  (cd ios && GLASS_TEAM="${GLASS_TEAM:-}" xcodegen >/dev/null)
  sim=$(xcrun simctl list devices available -j | jq -r '[.devices[][] | select(.name | startswith("iPhone"))][0].udid')
  # Signed for this machine alone: without it, no keychain or folder is shared with the extensions.
  ok=1
  (cd ios && xcodebuild -quiet -project Glass.xcodeproj -scheme Glass -destination "id=$sim" -derivedDataPath ../target/ios \
    -only-testing:GlassTests CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- test) || ok=
  xcrun simctl shutdown "$sim" 2>/dev/null || true
  [ -n "$ok" ] || exit 1
fi
if [ "$only" = all ] || [ "$only" = js ]; then
  step "JS unit tests"
  node --test tests/unit/*.test.mjs
fi
if [ "$only" = all ] || [ "$only" = e2e ]; then
  step "End-to-end (Chrome against glass --test)"
  # The `ci` profile (Cargo.toml) is optimized like release but builds in seconds; with
  # incremental compilation on, an edit rebuilds in about 3 s (release: about 2 min).
  CARGO_INCREMENTAL=1 cargo build --profile ci -p glass-host
  # remote.spec.mjs builds and serves the site.
  (cd site && npm ci --silent)
  (cd tests/e2e && npm ci --silent && GLASS_BIN="$PWD/../../target/ci/glass-host" npx playwright test)
fi
if [ "$only" = all ] || [ "$only" = site ]; then
  step "Site and API"
  (cd site && npm ci --silent)
  node --test tests/site/site.test.mjs
fi
if [ "$only" = all ] || [ "$only" = linux ]; then
  if docker info >/dev/null 2>&1; then
    step "Linux build and tests (Arch container)"
    scripts/linux/build.sh test
    step "Linux installer"
    tests/installer/linux.sh
  else
    step "Linux: skipped (Docker isn't running)"
  fi
fi
printf '\n\033[32mAll tests passed.\033[0m\n'
