#!/bin/sh
# Builds this checkout for this Mac and installs it to ~/.glass-dev. The running service stays
# on the old build until it's started again:
#   ~/.glass-dev/bin/glass setup --yes
set -eu
cd "$(dirname "$0")/.."

prefix="$HOME/.glass-dev"
# Signed with the same certificate every time, macOS keeps the permissions between builds.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')
[ -n "$identity" ] || { echo "no Apple Development certificate in the keychain (Xcode, Settings, Accounts)" >&2; exit 1; }

# GLASS_LOCAL_BUILD: no "Update to ..." in the menu, which would fetch the official release.
GLASS_LOCAL_BUILD=1 cargo build --release -p glass-host
mkdir -p target/now-playing
clang -dynamiclib -fobjc-arc -mmacosx-version-min=13.0 -framework Foundation \
  native/now-playing/now_playing.m -o target/now-playing/libglassnowplaying.dylib

rm -rf "$prefix.new"
mkdir -p "$prefix.new/bin" "$prefix.new/share/glass"
cp target/release/glass-host "$prefix.new/bin/glass"
cp -R web target/now-playing/libglassnowplaying.dylib "$prefix.new/share/glass/"
codesign --force --sign "$identity" --identifier dev.glassdesk.nowplaying "$prefix.new/share/glass/libglassnowplaying.dylib"
# With the hardened runtime no other program can load its own code into Glass, and with it the
# permission to see the screen and control the Mac.
codesign --force --sign "$identity" --identifier local.glass --options runtime \
  --entitlements scripts/local.entitlements "$prefix.new/bin/glass"
codesign --verify --strict "$prefix.new/bin/glass"
"$prefix.new/bin/glass" --version

# Moved, not copied over: macOS kills a running program whose file changes under it.
rm -rf "$prefix.old"
[ ! -d "$prefix" ] || mv "$prefix" "$prefix.old"
mv "$prefix.new" "$prefix"
rm -rf "$prefix.old"
echo "installed to $prefix"
