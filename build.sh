#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$root/Resources/Info.plist")"
destination="${1:-$root/Space Tempo $version.dmg}"
[[ "$destination" = /* && ( "$destination" = *.app || "$destination" = *.zip || "$destination" = *.dmg ) ]] || {
    echo "Provide an absolute .app, .dmg, or .zip path." >&2
    exit 2
}
if [[ "$destination" = *.dmg ]]; then
    dmg_python="${SPACETEMPO_DMG_PYTHON:-python3}"
    if ! "$dmg_python" -c 'import dmgbuild'; then
        echo 'Install dmgbuild in the build Python environment to create a disk image.' >&2
        exit 2
    fi
fi
parent="$(dirname "$destination")"
mkdir -p "$parent"
if [[ "$destination" = *.app && -e "$destination" ]]; then
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)"
    [[ "$identifier" == local.spacetempo.app ]] || { echo "The destination is another application." >&2; exit 2; }
fi

staging="$(mktemp -d /private/tmp/spacetempo-build.XXXXXX)"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/Space Tempo.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp -X "$root/Resources/Info.plist" "$bundle/Contents/"
cp -X "$root/Resources/SpaceTempo.icns" "$bundle/Contents/Resources/"
cp -RX "$root/Resources/zh-Hans.lproj" "$bundle/Contents/Resources/"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
target=arm64-apple-macosx14.0
bridge="$staging/WorkspaceBridge.o"
xcrun clang -fobjc-arc -O2 -isysroot "$sdk" -target "$target" \
    -c "$root/Sources/WorkspaceBridge.m" -o "$bridge"
xcrun swiftc -swift-version 5 -O -sdk "$sdk" -target "$target" \
    -module-cache-path "$staging/module-cache" -parse-as-library \
    -import-objc-header "$root/Sources/WorkspaceBridge.h" "$root"/Sources/*.swift "$bridge" \
    -o "$bundle/Contents/MacOS/SpaceTempo"
/usr/bin/xattr -rd com.apple.FinderInfo "$bundle" 2>/dev/null || true
/usr/bin/xattr -rd com.apple.ResourceFork "$bundle" 2>/dev/null || true
identity="${SPACETEMPO_SIGN_IDENTITY:--}"
signing=(--force --sign "$identity" --options runtime)
if [[ "$identity" == - ]]; then signing+=(--timestamp=none); fi
/usr/bin/codesign "${signing[@]}" "$bundle"
/usr/bin/codesign --verify --strict "$bundle"

if [[ "$destination" = *.dmg ]]; then
    image="$staging/Space Tempo.dmg"
    "$dmg_python" -m dmgbuild -s "$root/Tools/DiskImageSettings.py" -D "app=$bundle" "Space Tempo" "$image"
    if [[ "$identity" != - ]]; then
        /usr/bin/codesign --sign "$identity" --identifier local.spacetempo.dmg "$image"
        /usr/bin/codesign --verify "$image"
    fi
    /usr/bin/hdiutil verify "$image"
    mv "$image" "$destination"
elif [[ "$destination" = *.zip ]]; then
    /usr/bin/ditto -c -k --keepParent --norsrc "$bundle" "$staging/Space Tempo.zip"
    mv "$staging/Space Tempo.zip" "$destination"
else
    backup=
    if [[ -e "$destination" ]]; then
        backup="$(mktemp -d "$parent/.spacetempo-backup.XXXXXX")"
        mv "$destination" "$backup/previous.app"
    fi
    if ! mv "$bundle" "$destination" || ! /usr/bin/codesign --verify --strict "$destination"; then
        if [[ -e "$destination" ]] && ! mv "$destination" "$staging/failed.app"; then
            if [[ -n "$backup" ]]; then printf 'Previous app retained at %s\n' "$backup/previous.app" >&2; fi
            exit 1
        fi
        if [[ -n "$backup" ]]; then
            if ! mv "$backup/previous.app" "$destination"; then
                printf 'Previous app retained at %s\n' "$backup/previous.app" >&2
                exit 1
            fi
            rmdir "$backup"
        fi
        exit 1
    fi
    if [[ -n "$backup" ]]; then rm -rf "$backup"; fi
fi
printf '%s\n' "$destination"
