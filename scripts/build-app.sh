#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${CONFIGURATION:-release}"
read -r version build < VERSION
[[ "$build" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid build number.' >&2; exit 1; }
if [[ -n "${MUTY_RELEASE_VERSION:-}" ]]; then
    version="$MUTY_RELEASE_VERSION"
    build="$((build + 1))"
fi
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$ ]] || { printf '%s\n' 'Invalid release version.' >&2; exit 1; }
bash scripts/build-ssh-deps.sh
swift build --build-system native -c "$configuration"
bin="$(swift build --build-system native -c "$configuration" --show-bin-path)"
mkdir -p "$PWD/dist"
stage="$(mktemp -d "$PWD/dist/.muty.XXXXXXXX")"
app="$stage/muty.app"
target="$PWD/dist/muty.app"
cleanup() {
    if [[ ! -e "$target" && ( -e "$stage/previous.app" || -L "$stage/previous.app" ) ]]; then
        mv "$stage/previous.app" "$target" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/muty" "$app/Contents/MacOS/muty"
install -m 644 "$PWD/Sources/SecureCRTSupport/LICENSE" "$app/Contents/Resources/SecureCRTSupport-LICENSE"
install -m 644 "$PWD/.build/checkouts/SwiftTerm/LICENSE" "$app/Contents/Resources/SwiftTerm-LICENSE"
install -m 644 "$PWD/Assets/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
ditto "$bin/SwiftTerm_SwiftTerm.bundle" "$app/Contents/Resources/SwiftTerm_SwiftTerm.bundle"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>muty</string>
<key>CFBundleDisplayName</key><string>muty</string>
<key>CFBundleExecutable</key><string>muty</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundleIdentifier</key><string>local.muty.app</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>UTExportedTypeDeclarations</key><array><dict>
<key>UTTypeIdentifier</key><string>local.muty.sftp-items</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
<key>UTTypeDescription</key><string>muty remote file selection</string>
</dict></array>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${version%-rc.*}" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :MutyReleaseVersion string $version" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build" "$app/Contents/Info.plist"
# Bundle the actual dylibs selected by the linker.
frameworks="$app/Contents/Frameworks"
mkdir -p "$frameworks"
dependencies() {
    otool -L "$1" | awk '/compatibility version/ {print $1}'
}
ssh_dylib="$(dependencies "$app/Contents/MacOS/muty" | awk '/^\/.*\/libssh\.[0-9]+\.dylib$/')"
crypto_dylib="$(dependencies "$ssh_dylib" | awk '/^\/.*\/libcrypto\.[0-9]+\.dylib$/')"
ssh_name="${ssh_dylib##*/}"
crypto_name="${crypto_dylib##*/}"
install -m 755 "$ssh_dylib" "$frameworks/$ssh_name"
install -m 755 "$crypto_dylib" "$frameworks/$crypto_name"
install_name_tool -id "@rpath/$ssh_name" "$frameworks/$ssh_name"
install_name_tool -id "@rpath/$crypto_name" "$frameworks/$crypto_name"
install_name_tool -change "$crypto_dylib" "@loader_path/$crypto_name" "$frameworks/$ssh_name"
install_name_tool -change "$ssh_dylib" "@loader_path/../Frameworks/$ssh_name" \
    -change "$crypto_dylib" "@loader_path/../Frameworks/$crypto_name" "$app/Contents/MacOS/muty"

minimum=14.0
for binary in "$app/Contents/MacOS/muty" "$frameworks/$ssh_name" "$frameworks/$crypto_name"; do
    while IFS= read -r dependency; do
        case "$dependency" in
            /usr/lib/*|/System/Library/*) ;;
            "@loader_path/../Frameworks/$ssh_name"|"@loader_path/../Frameworks/$crypto_name"|"@loader_path/$crypto_name"|"@rpath/$ssh_name"|"@rpath/$crypto_name") ;;
            *) printf 'Unbundled dependency in %s: %s\n' "$binary" "$dependency" >&2; exit 1 ;;
        esac
    done < <(dependencies "$binary")
    minimum="$(xcrun vtool -show-build "$binary" | awk -v minimum="$minimum" '
        function version(v, a) { split(v,a,"."); return a[1]*1000000+a[2]*1000+a[3] }
        $1=="minos" { if (version($2)>version(minimum)) minimum=$2 }
        END { print minimum }
    ')"
done
[[ "$minimum" == 14.0 ]] || { printf 'Bundled code requires macOS %s (expected 14.0).\n' "$minimum" >&2; exit 1; }
install -m 644 "$(dirname "$ssh_dylib")/../COPYING" "$app/Contents/Resources/libssh-LICENSE"
install -m 644 "$(dirname "$crypto_dylib")/../LICENSE.txt" "$app/Contents/Resources/OpenSSL-LICENSE"

identity="${SIGN_IDENTITY:--}"
codesign --force --sign "$identity" "$frameworks/$crypto_name"
codesign --force --sign "$identity" "$frameworks/$ssh_name"
codesign --force --sign "$identity" --identifier local.muty.app "$app"
codesign --verify --deep --strict "$app"
# Replace the whole bundle so removed resources cannot survive a rebuild.
if [[ -e "$target" || -L "$target" ]]; then
    mv "$target" "$stage/previous.app"
fi
mv "$app" "$target"
if [[ -n "${MUTY_RELEASE_VERSION:-}" ]]; then
    printf '%s %s\n' "$version" "$build" > VERSION
fi
printf '\nmuty %s (%s)\n%s\n' "$version" "$build" "$target"
