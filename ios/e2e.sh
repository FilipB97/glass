#!/bin/bash
# The app's tests in a simulator, with a fake computer for the ones that open a session.
# SIM="iPhone 17 Pro Max" ios/e2e.sh; SHOTS=<dir> keeps the screenshots.
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build -p glass-host --locked
dir=$(mktemp -d)
export GLASS_CONFIG_DIR="$dir/config" GLASS_CODEX_PATH=/nonexistent GLASS_CLAUDE_PATH="$PWD/tests/e2e/fixtures/fake-claude.mjs"
target/debug/glass-host --test --bind 127.0.0.1 --http-port 21777 --https-port 0 --wt-port 21778 --downloads-dir "$dir/downloads" --log-dir "$dir/logs" >/dev/null 2>&1 &
host=$!
trap 'kill $host ${apple:-}; rm -rf "$dir"' EXIT
for _ in $(seq 50); do curl -sf localhost:21777/config.json >/dev/null && break; sleep 0.2; done
# Notifications reach the simulator without Apple.
node ios/apple.mjs 127.0.0.1:21777 "${SIM:-iPhone 17 Pro}" & apple=$!
cd ios
xcodegen >/dev/null
TEST_RUNNER_GLASS_APPLE=1 TEST_RUNNER_GLASS_HOST=127.0.0.1:21777 TEST_RUNNER_GLASS_TOKEN=$(../target/debug/glass-host token | tail -1) TEST_RUNNER_GLASS_SHOTS=${SHOTS:-} \
  xcodebuild -project Glass.xcodeproj -scheme Glass -destination "platform=iOS Simulator,name=${SIM:-iPhone 17 Pro}" -derivedDataPath build test
