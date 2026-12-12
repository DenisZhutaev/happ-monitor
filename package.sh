#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
app="${HAPP_BUILD_OUTPUT:-$PWD/.build/Happ Monitor.app}"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
arch=$(lipo -archs "$app/Contents/MacOS/HappMonitor" | tr ' ' '-')
stage=$(mktemp -d /private/tmp/hm-package.XXXXXX)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/disk" "$PWD/dist"
ditto --noextattr --norsrc "$app" "$stage/disk/Happ Monitor.app"
codesign --verify --deep --strict "$stage/disk/Happ Monitor.app"
ln -s /Applications "$stage/disk/Applications"
name="Happ-Monitor-$version-$arch.dmg"
hdiutil create -quiet -volname "Happ Monitor $version" -srcfolder "$stage/disk" -format UDZO -fs HFS+ "$stage/$name"
hdiutil verify "$stage/$name"
mv "$stage/$name" "dist/$name"
shasum -a 256 "dist/$name"
