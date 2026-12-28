#!/bin/sh
# Builds the app's native half (crates/glass-ios) for what Xcode is building, next to the app.
set -eu
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$(dirname "$0")/.."
case "$PLATFORM_NAME" in
  iphonesimulator) target=aarch64-apple-ios-sim ;;
  *) target=aarch64-apple-ios ;;
esac
# Video and sound aren't usable without optimizing: a debug app gets the quicker release build.
[ "$CONFIGURATION" = Release ] && profile=release || profile=ci
# Xcode's variables are for its own target; build scripts here also build for this Mac.
env -i HOME="$HOME" PATH="$PATH" ${CARGO_TARGET_DIR:+CARGO_TARGET_DIR="$CARGO_TARGET_DIR"} \
  DEVELOPER_DIR="$DEVELOPER_DIR" IPHONEOS_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
  cargo build -p glass-ios --locked --target "$target" --profile "$profile"
cp "${CARGO_TARGET_DIR:-target}/$target/$profile/libglass_ios.a" "$BUILT_PRODUCTS_DIR/libglass_ios.a"
