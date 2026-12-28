#!/bin/sh
# Ships the version in Cargo.toml, on a Mac with the signing key (~/.config/glass-release):
# tests, builds and signs the Mac downloads here, tags, waits for the Release workflow to put
# the Linux and Windows ones in a draft, adds the Mac ones and publishes it. Then deploys
# glassdesk.dev with wrangler (your own `wrangler login`) so the installer, downloads and
# in-app updates serve it, and updates the Homebrew cask.
# Run from main once the release PR merged.
#   scripts/release.sh            test, build, tag, wait, publish, deploy
#   scripts/release.sh deploy     just the deploy (the GitHub release already exists)
set -eu
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -1)
tag="v$version"
repo=Ntarasiuk/glass

if [ "${1:-}" != deploy ]; then
  git fetch -q origin main --tags
  test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" || { echo "Check out an up-to-date main first."; exit 1; }
  grep -qx "## $version" CHANGELOG.md || { echo "CHANGELOG.md has no '## $version' entry."; exit 1; }
  [ "$(uname -s)" = Darwin ] || { echo "The Mac downloads are built here: run this on a Mac."; exit 1; }
  # Only what's committed goes into a release.
  stray=$(git status --porcelain --ignored -- crates web native Cargo.toml Cargo.lock)
  [ -z "$stray" ] || { echo "Not in the commit, so not in a release:"; echo "$stray"; exit 1; }
  if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    test "$(git rev-parse "$tag^{commit}")" = "$(git rev-parse HEAD)" || { echo "$tag is already on another commit."; exit 1; }
  fi
  if [ "$(gh release view "$tag" -R "$repo" --json isDraft -q .isDraft 2>/dev/null)" = false ]; then
    echo "$tag is already published. To deploy it: scripts/release.sh deploy"; exit 1
  fi

  # The Mac downloads first: a problem here stops before anything is tagged. Leaves some
  # processors free, for whoever is using this Mac.
  cpus=$(sysctl -n hw.ncpu)
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(( cpus > 5 ? cpus - 4 : 1 ))}"
  nice scripts/test.sh mac
  rm -f dist/glass-"$version"-darwin-*
  GLASS_RELEASE=1 nice scripts/package.sh macos

  if ! git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    git tag "$tag"
    git push -q origin "$tag"
    echo "Tagged $tag."
  fi
  # The run for this tag's commit, once GitHub has started it (a tag made again, after a
  # cancelled release, still lists the old run under its name).
  run=
  commit=$(git rev-parse "$tag^{commit}")
  for _ in $(seq 60); do
    run=$(gh run list -R "$repo" -w Release -b "$tag" -c "$commit" -L 1 --json databaseId -q '.[0].databaseId')
    [ -n "$run" ] && break
    sleep 5
  done
  [ -n "$run" ] || { echo "No Release run started for $tag."; exit 1; }
  # Polled rather than `gh run watch`, which gives up on the first network hiccup.
  while :; do
    state=$(gh run view "$run" -R "$repo" --json status,conclusion -q '.status + " " + .conclusion' 2>/dev/null) || { sleep 30; continue; }
    case "$state" in
      "completed success") echo "The Linux and Windows downloads are ready."; break ;;
      completed*) echo "The Release run ended: ${state#completed }. See: gh run view $run -R $repo"; exit 1 ;;
    esac
    sleep 30
  done

  gh release upload "$tag" -R "$repo" --clobber dist/glass-"$version"-darwin-*
  # Every download, each with its checksum, before anyone can see it.
  assets=$(gh release view "$tag" -R "$repo" --json assets -q '.assets[].name')
  for file in darwin-universal.tar.gz darwin-arm64.tar.gz darwin-x86_64.tar.gz \
    linux-x86_64.tar.gz linux-aarch64.tar.gz \
    windows-x86_64.zip windows-x86_64.msi windows-arm64.zip windows-arm64.msi; do
    for name in "glass-$version-$file" "glass-$version-$file.sha256"; do
      echo "$assets" | grep -qxF "$name" || { echo "The draft of $tag has no $name."; exit 1; }
    done
  done
  # A version with a suffix is a pre-release: never "Latest", and the site keeps the last release.
  case "$version" in
    *-*) gh release edit "$tag" -R "$repo" --draft=false >/dev/null; echo "Pre-release $tag published."; exit 0 ;;
    *) gh release edit "$tag" -R "$repo" --draft=false --latest >/dev/null; echo "Release $tag published." ;;
  esac
fi

[ "$(gh release view "$tag" -R "$repo" --json isDraft -q .isDraft)" = false ] || { echo "$tag isn't published on GitHub yet."; exit 1; }

# Deploy from a clean copy of the tag; the build fetches the release files into its ../dist.
tree=$(mktemp -d)/glass
git worktree add -q --detach "$tree" "$tag"
trap 'git worktree remove --force "$tree"' EXIT
(cd "$tree/site" && npm ci --no-audit --no-fund && npm run deploy)

# Live: the update check and the installer must see the new version.
served=
for _ in $(seq 12); do
  live=$(curl -fsS "https://glassdesk.dev/version.json?$(date +%s)" | sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p')
  [ "$live" = "$version" ] && { echo "glassdesk.dev serves $version."; served=1; break; }
  sleep 5
done
[ -n "$served" ] || { echo "glassdesk.dev still serves ${live:-nothing} (expected $version)."; exit 1; }

# The release is out either way; only the Homebrew cask would be behind.
scripts/homebrew.sh "$version" || { echo "The Homebrew cask wasn't updated. Try again: scripts/homebrew.sh $version"; exit 1; }
