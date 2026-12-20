#!/bin/bash
# Builds a td release of this fork and, with PUBLISH=1, publishes it to the fork's GitHub
# Releases, where the fork's updater looks for latest.json.
#
#   tsembed/release.sh 2.3.2.1            # build into macos/dist/v2.3.2.1-td, publish nothing
#   PUBLISH=1 tsembed/release.sh 2.3.2.1  # also create GitHub release v2.3.2.1-td
#
# td version = <upstream version>.<td revision>, shown as e.g. 2.3.2.1-td. The updater's
# SemVer drops the "-td" suffix and compares 2.3.2.1 numerically, so bump the td revision
# for a fork-only change and restart it at 1 after merging a new upstream release.
set -euo pipefail

version=${1:?usage: tsembed/release.sh <upstream>.<td revision>   e.g. 2.3.2.1}
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Error: version must look like 2.3.2.1" >&2; exit 2; }
td_version="$version-td"
tag="v$td_version"
repo=davidfuzju/tailremote
root=$(cd "$(dirname "$0")/.." && pwd)
arch=${ARCH:-$(uname -m)}
case "$arch" in
    arm64) platform=macos-arm64 ;;
    x86_64) platform=macos-x86_64 ;;
    *) echo "Error: unsupported arch $arch" >&2; exit 2 ;;
esac

"$root/tsembed/build.sh"
"$root/macos/build.sh"
app="$root/macos/.build/TailRemote.app"

# Stamp the td version, then sign again with the identity build.sh chose.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $td_version" "$app/Contents/Info.plist"
identity=${SIGN_IDENTITY:-$(codesign -dvv "$app" 2>&1 | awk -F= '/^Authority=/ && !n++ {print $2}')}
codesign --force --sign "${identity:--}" --timestamp=none "$app"
codesign --verify --deep --strict "$app"

dist="$root/macos/dist/$tag"
base="TailRemote-$td_version-$arch"
rm -rf "$dist"
mkdir -p "$dist/.dmg-staging"

# Updater archive.
COPYFILE_DISABLE=1 tar -C "$(dirname "$app")" -cf - "$(basename "$app")" | xz -9e > "$dist/$base.tar.xz"

# Installer for a first install by hand.
cp -R "$app" "$dist/.dmg-staging/TailRemote.app"
ln -s /Applications "$dist/.dmg-staging/Applications"
hdiutil create -volname "TailRemote" -srcfolder "$dist/.dmg-staging" -fs HFS+ -layout NONE -ov -format ULMO "$dist/$base.dmg" >/dev/null
rm -rf "$dist/.dmg-staging"

sha=$(shasum -a 256 "$dist/$base.tar.xz" | awk '{print $1}')
url="https://github.com/$repo/releases/download/$tag/$base.tar.xz"
python3 -I - "$dist/latest.json" "$td_version" "$platform" "$url" "$sha" <<'EOF'
import json, sys
path, version, platform, url, sha = sys.argv[1:]
manifest = {"version": version, "platforms": {platform: {"version": version, "url": url, "sha256": sha}}}
with open(path, "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
EOF

ls -lh "$dist"
if [[ "${PUBLISH:-0}" != "1" ]]; then
    echo "Built $tag (not published). Publish with: PUBLISH=1 $0 $version"
    exit 0
fi

head=$(git -C "$root" rev-parse HEAD)
git -C "$root" branch -r --contains "$head" | grep -q "origin/" || { echo "Error: push $head to origin first" >&2; exit 1; }
gh release create "$tag" --repo "$repo" --target "$head" --title "TailRemote $td_version" \
    --notes "td build of upstream $(cut -d. -f1-3 <<<"$version") with the embedded tailnet." \
    "$dist/$base.tar.xz" "$dist/$base.dmg" "$dist/latest.json"
