# Phomemo A285M for macOS

Print to a Phomemo A285M over Bluetooth LE from the **macOS Print dialog** or
with **`a285m`** in Terminal. This is an independent driver for the 203 dpi
(8 dots/mm) monochrome thermal printer.

| Use | What you get |
| --- | --- |
| macOS Print dialog | An A4 CUPS queue with roll and sheet settings, print density, and roll auto-crop |
| Command line | Print text, images, and PDFs, check printer status, and preview the raster without using paper |

## Install

On an Apple Silicon Mac running macOS 27.2 or newer, download the `.pkg` from
[the latest release](https://github.com/diegotl/phomemo-a285m/releases/latest).
Double-click the package and follow the installer prompts. You can then select
**Phomemo A285M** in the macOS Print dialog.

## Build

The current build uses an Apple Silicon Mac, Xcode Command Line Tools, and
Homebrew's LZO library. Run these commands from the repository root.

```sh
brew install lzo
make all cups
```

The build produces `build/a285m` and `build/rastertoa285m`. Use `make all`
for the CLI alone.

## Try the CLI

Check that the printer is visible and generate a PNG preview. The dry run
writes the printer commands to a file and skips the Bluetooth connection.

```sh
./build/a285m status
./build/a285m print --text "Hello from macOS" --dry-run \
  -o /tmp/a285m-job.bin --preview /tmp/a285m-preview.png
```

To print, turn on the printer, load thermal paper, and disconnect the phone app
if it is connected.

```sh
./build/a285m print --pdf document.pdf
```

## Install from a source build

```sh
sudo ./cups/install.sh
```

Select **Phomemo A285M** in the Print dialog and choose **A4**. The queue
defaults to **Roll** and trims blank rows at the top and bottom. The Bluetooth
bridge runs in your user session, starts when a job arrives, and exits after
60 seconds idle. If macOS prompts for Bluetooth access, allow **a285m** under
**System Settings → Privacy & Security → Bluetooth**.

The same queue works with `lp -d Phomemo_A285M -o fit-to-page document.pdf`.
See the [CUPS guide](docs/CUPS.md) for options, troubleshooting, and removal.

## Uninstall

If you installed the `.pkg`, download **Source code (zip)** from the
[release you installed](https://github.com/diegotl/phomemo-a285m/releases) and
unzip it. If you built from source, use your existing checkout.

From that folder, run this command in Terminal using the macOS account where
the printer was set up.

```sh
sudo ./cups/uninstall.sh
```

The script removes the print queue, driver files, and your LaunchAgent. See
the [CUPS guide](docs/CUPS.md#remove-the-driver) for removing the package
receipt and Bluetooth permission entry.

## Compatibility

- **Tested setup.** Apple Silicon, macOS 27.2.1, and Phomemo A285M firmware
  2.0.0. The tested printer uses Bluetooth LE for data, and its USB-C port
  charges the device.
- **Paper.** Full-width A4 roll printing was verified on hardware. A4 sheet
  mode and multi-page CUPS output have been exercised through the software
  path, with physical validation still pending.
- **Battery.** Status shows a battery level when the printer sends a report.
  The print path can continue with a warning when the level is unknown.
- **CUPS.** The driver uses a PPD-based queue. macOS 27 reports a deprecation
  warning for this type of queue.

## Documentation

- [CLI guide](docs/CLI.md)
- [CUPS installation and operation](docs/CUPS.md)
- [BLE protocol reference](docs/PROTOCOL.md)
- [Interoperability findings and hardware tests](docs/FINDINGS.md)
- [Building the release installer](docs/RELEASING.md)

The CLI lives in `Sources/CLI`, the CoreBluetooth transport in
`Sources/Bluetooth`, and the rasterizer and printer commands in
`Sources/Printing`. The user-session bridge and CUPS backend implementation
are in `Sources/CUPS`. The CUPS filter, PPD, and installer scripts are in
`cups/`.

## License

The project's source is covered by the [MIT license](LICENSE). The release
installer includes CLI and CUPS filter binaries that statically link
[LZO](https://formulae.brew.sh/formula/lzo). The combined binaries are
distributed under GPL-2.0-or-later with corresponding source.

Phomemo is a trademark of its respective owner. This project is independent
of Phomemo.
