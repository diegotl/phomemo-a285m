#!/bin/bash

set -euo pipefail

usage() {
    echo "Usage: $0 [--unsigned] /path/to/lzo-2.10.tar.gz" >&2
    exit 2
}

unsigned=false
if [[ "${1:-}" == --unsigned ]]; then
    unsigned=true
    shift
fi
[[ $# == 1 && -f "$1" ]] || usage

repo="$(cd "$(dirname "$0")/../.." && pwd)"
lzo_archive="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
lzo_sha=c0f892943208266f9b6543b3ae308fab6284c5c90e627931446fb49b4221a072
build_target=27.2
package_id=dev.trevisa.a285m.installer
output="$repo/build/release"

if [[ "$(uname -m)" != arm64 ]]; then
    echo "Run the release build natively on Apple Silicon." >&2
    exit 1
fi
printf '%s  %s\n' "$lzo_sha" "$lzo_archive" | shasum -a 256 -c -

work="$(mktemp -d "${TMPDIR:-/tmp}/phomemo-a285m.XXXXXX")"
trap 'rm -rf "$work"' EXIT
source_root="$repo"
if ! $unsigned; then
    : "${A285M_APP_SIGNING_IDENTITY:?Set the Developer ID Application identity}"
    : "${A285M_INSTALLER_SIGNING_IDENTITY:?Set the Developer ID Installer identity}"
    if [[ -z "${A285M_NOTARY_PROFILE:-}" ]]; then
        : "${A285M_ASC_PROFILE:?Set a notarytool Keychain profile or an asc authentication profile}"
        command -v asc >/dev/null
    fi
    if [[ -n "$(git -C "$repo" status --porcelain --untracked-files=normal)" ]]; then
        echo "Commit the release sources before building the signed package." >&2
        exit 1
    fi
    revision="$(git -C "$repo" rev-parse HEAD)"
    source_root="$work/source/phomemo-a285m"
    mkdir -p "$source_root"
    git -C "$repo" archive "$revision" | tar -xf - -C "$source_root"
fi

version="$(plutil -extract CFBundleShortVersionString raw "$source_root/cups/A285M-Info.plist")"
cli_version="$(plutil -extract CFBundleShortVersionString raw "$source_root/Sources/CLI/Info.plist")"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$cli_version" != "$version" ]]; then
    echo "The CLI and daemon must use the same release version." >&2
    exit 1
fi
name="Phomemo-A285M-$version-macos-arm64"
pkg_name="$name.pkg"
if $unsigned; then
    pkg_name="$name-UNSIGNED.pkg"
fi

export MACOSX_DEPLOYMENT_TARGET="$build_target"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
tar -xf "$lzo_archive" -C "$work"
(
    cd "$work/lzo-2.10"
    CC="$(xcrun --find clang)" CFLAGS="-O2 -arch arm64" \
        ./configure --disable-shared --enable-static --prefix="$work/lzo"
    make install
)
make -C "$source_root" BUILD_DIR="$work/bin" LZO_PREFIX="$work/lzo" \
    SWIFTFLAGS="-module-cache-path \"$work/swift-modules\"" all cups

payload="$work/payload"
app="$payload/usr/local/libexec/a285m/A285M.app"
scripts="$work/scripts"
mkdir -p "$scripts"
install -d "$app/Contents/MacOS" "$app/Contents/Resources" "$payload/usr/local/bin" \
    "$payload/usr/libexec/cups/backend" "$payload/usr/libexec/cups/filter" \
    "$payload/Library/Printers/PPDs/Contents/Resources"
install -m 755 "$work/bin/a285m" "$payload/usr/local/bin/a285m"
install -m 755 "$work/bin/a285m" "$app/Contents/MacOS/a285m"
install -m 644 "$source_root/cups/A285M-Info.plist" "$app/Contents/Info.plist"
install -m 755 "$work/bin/rastertoa285m" "$payload/usr/libexec/cups/filter/rastertoa285m"
install -m 755 "$source_root/cups/backend/a285m" "$payload/usr/libexec/cups/backend/a285m"
install -m 644 "$source_root/cups/Phomemo-A285M.ppd" "$payload/Library/Printers/PPDs/Contents/Resources/"
install -m 644 "$source_root/LICENSE" "$app/Contents/Resources/LICENSE"
install -m 644 "$work/lzo-2.10/COPYING" "$app/Contents/Resources/LZO-COPYING"
install -m 644 "$work/lzo-2.10/AUTHORS" "$app/Contents/Resources/LZO-AUTHORS"
install -m 755 "$source_root/packaging/macos/preinstall" "$source_root/packaging/macos/postinstall" "$scripts/"
install -m 755 "$source_root/cups/configure.sh" "$scripts/"
install -m 644 "$source_root/cups/com.phomemo.a285m.daemon.plist" "$scripts/"
cat > "$app/Contents/Resources/NOTICE.txt" <<NOTICE
The CLI and CUPS filter in this package statically link LZO 2.10.
LZO is copyright Markus Franz Xaver Johannes Oberhumer.
The combined binaries are distributed under GPL-2.0-or-later.
The project source retains its MIT license.

Corresponding source for this release is available at
https://github.com/diegotl/phomemo-a285m/releases/tag/v$version
NOTICE

sign_args=()
if ! $unsigned; then
    sign_args=(--sign "$A285M_INSTALLER_SIGNING_IDENTITY")
    codesign --force --sign "$A285M_APP_SIGNING_IDENTITY" --options runtime --timestamp "$payload/usr/local/bin/a285m"
    codesign --force --sign "$A285M_APP_SIGNING_IDENTITY" --options runtime --timestamp \
        --identifier dev.trevisa.a285m.filter "$payload/usr/libexec/cups/filter/rastertoa285m"
    codesign --force --sign "$A285M_APP_SIGNING_IDENTITY" --options runtime --timestamp "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"

pkgbuild --root "$payload" --install-location / --scripts "$scripts" --ownership recommended \
    --identifier "$package_id" --version "$version" "$work/driver.pkg"
cat > "$work/Distribution.xml" <<DISTRIBUTION
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Phomemo A285M $version</title>
    <options customize="never" hostArchitectures="arm64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <allowed-os-versions><os-version min="$build_target"/></allowed-os-versions>
    <choices-outline><line choice="driver"/></choices-outline>
    <choice id="driver" title="Phomemo A285M"><pkg-ref id="$package_id"/></choice>
    <pkg-ref id="$package_id" version="$version">driver.pkg</pkg-ref>
</installer-gui-script>
DISTRIBUTION
if $unsigned; then
    productbuild --distribution "$work/Distribution.xml" --package-path "$work" "$work/$pkg_name"
else
    productbuild --distribution "$work/Distribution.xml" --package-path "$work" "${sign_args[@]}" "$work/$pkg_name"
    if [[ -n "${A285M_NOTARY_PROFILE:-}" ]]; then
        xcrun notarytool submit "$work/$pkg_name" --keychain-profile "$A285M_NOTARY_PROFILE" --wait
    else
        asc --profile "$A285M_ASC_PROFILE" notarization submit --file "$work/$pkg_name" --wait
    fi
    xcrun stapler staple "$work/$pkg_name"
    xcrun stapler validate "$work/$pkg_name"
    pkgutil --check-signature "$work/$pkg_name"
    spctl --assess --type install "$work/$pkg_name"

    install -m 644 "$lzo_archive" "$work/source/lzo-2.10.tar.gz"
    printf 'Phomemo A285M %s\nCommit %s\n\nSee phomemo-a285m/docs/RELEASING.md for build instructions.\n' \
        "$version" "$revision" > "$work/source/README.txt"
    tar -czf "$work/$name-corresponding-source.tar.gz" -C "$work" source
fi

mkdir -p "$output"
install -m 644 "$work/$pkg_name" "$output/"
if ! $unsigned; then
    source_name="$name-corresponding-source.tar.gz"
    install -m 644 "$work/$source_name" "$output/"
    (
        cd "$output"
        shasum -a 256 "$pkg_name" "$source_name" > "$name-SHA256SUMS.txt"
    )
fi
echo "Built $output/$pkg_name"
