# Building the macOS installer

The installer targets Apple Silicon on macOS 27.2 or newer. It includes the
CLI and CUPS filter, installs the Bluetooth bridge, and creates the A4 queue
for the user signed in to the macOS desktop.

## Prepare the build

Use an Apple Silicon Mac with Xcode Command Line Tools. Download the
[LZO 2.10 source archive](https://www.oberhumer.com/opensource/lzo/download/lzo-2.10.tar.gz).
The build checks its SHA-256 and compiles LZO from that archive.

Build a local test package from the working tree:

```sh
./packaging/macos/build.sh --unsigned /path/to/lzo-2.10.tar.gz
```

The result is in `build/release/` and has an `-UNSIGNED.pkg` suffix.

## Sign and notarize

Start from the commit intended for the release. Import the Developer ID
Application and Developer ID Installer signing identities into Keychain, and
store the notarization login as a `notarytool` Keychain profile. Use
[Apple’s Developer ID instructions](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/)
and [notarization instructions](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow).

```sh
A285M_APP_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
A285M_INSTALLER_SIGNING_IDENTITY="Developer ID Installer: Your Name (TEAMID)" \
A285M_NOTARY_PROFILE="phomemo-notary" \
  ./packaging/macos/build.sh /path/to/lzo-2.10.tar.gz
```

If `asc` already has an authenticated App Store Connect team profile with
Apple Notary API access, set `A285M_ASC_PROFILE` to that profile name in
place of `A285M_NOTARY_PROFILE`.

The build signs the executables and installer, submits the installer to Apple,
and staples the notarization ticket. It also creates a corresponding source
archive containing the exact project revision and LZO archive used to build
the package, plus a SHA-256 checksum file.

## Verify the download

Install the signed package on an Apple Silicon Mac running a supported macOS
version. While signed in to the desktop, check that `Phomemo A285M` appears
in the macOS Print dialog and exposes A4. Run CLI and CUPS dry runs, approve
Bluetooth access when prompted, and verify status against the printer.
For hardware print tests, obtain explicit permission first.

Publish a GitHub Release from the verified commit with the signed `.pkg`,
corresponding source archive, and checksum file. Include the supported
platform and known hardware limitations in the release notes.
