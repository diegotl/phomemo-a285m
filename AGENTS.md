# AGENTS.md — Phomemo A285M

## Read first

Before making changes, read `docs/PROTOCOL.md`, `docs/CUPS.md`,
`docs/CLI.md`, and `docs/FINDINGS.md`.

## Project

Native macOS CLI and CUPS driver for the Phomemo A285M thermal printer.
The tested unit is A4-width (210 mm), uses BLE for data, and runs firmware
2.0.0. The print head is **203 DPI (8 dots/mm)**, not the 300 DPI in the
vendor spec; see `docs/FINDINGS.md` section 10.

## Hard constraints

- **Do not print without explicit user permission.** Dry-run and status are safe.
- The CUPS driver is **A4-only**. Do not reintroduce right-half printing, 55 mm
  page sizes, `RightHalf`, `--right`, or `--content-width-mm`.
- Keep `liblzo2` **statically linked** into the CLI and CUPS filter. macOS CUPS
  sandboxes child processes and denies `/opt/homebrew` at dyld time.
- The CUPS daemon runs in the user session because CUPS system users cannot hold
  the Bluetooth TCC permission. Do not move BLE into the filter/backend.
- The printer accepts one BLE connection at a time. Disconnect the phone app
  when testing.
- Use **Write Request** (`withResponse`), 180/182-byte chunks, and wait for the
  ATT write callback. Do not switch to Write Command.
- Wait for `1A 0F 0C` (motor stopped) before reporting job completion.
- Render at **203 DPI** (A4 = 1680 dots, 210 bytes per row). Do not go back to
  300 DPI: it prints 1.48x too large and cuts off the right side.

## Build and install

```sh
make all cups              # CLI + CUPS filter
sudo ./cups/install.sh     # installs CLI, app bundle, filter, backend, PPD, queue
```

The installer requires `build/a285m` and `build/rastertoa285m` to exist.
It installs:

- `/usr/local/bin/a285m`
- `/usr/local/libexec/a285m/A285M.app` (daemon)
- `/usr/libexec/cups/filter/rastertoa285m`
- `/usr/libexec/cups/backend/a285m`
- `/Library/Printers/PPDs/Contents/Resources/Phomemo-A285M.ppd`
- `~/Library/LaunchAgents/com.phomemo.a285m.daemon.plist`

launchd listens on `127.0.0.1:9100` and starts the daemon on demand.
The daemon exits after 60 seconds idle. Re-signing the app may cause macOS
to ask for Bluetooth permission again.

## Safe validation (no paper)

```sh
./build/a285m status --verbose
./build/a285m print --text "test" --dry-run -o /tmp/test.bin --preview /tmp/test.png
cupsfilter -P cups/Phomemo-A285M.ppd -m application/vnd.cups-raster \
  /tmp/test.pdf > /tmp/test.raster
./build/rastertoa285m 1 test test 1 'AutoCrop=True' \
  < /tmp/test.raster > /tmp/test.bin
```

To exercise CUPS without printing, stop the LaunchAgent, run
`a285m daemon --port 9100 --once --dry-run`, submit an `lp` job, then restore
the agent. See `docs/CUPS.md`.

## Current state

Implemented and installed:

- A4-only CUPS queue `Phomemo_A285M` with `MediaType` (Roll/Sheet), `Density`,
  `AutoCrop`, and `Rendering` (Sharp/Photo). No `RightHalf`.
- CUPS sends 8-bit grayscale; the filter thresholds or dithers it. Do not
  return to CUPS 1-bit output, which speckles the edges of scaled QR codes.
- Official LZO compressed raster, 4096-byte blocks, static LZO.
- `a285m status` shows serial/firmware and battery when the printer reports it.
- Daemon logs firmware/serial per job; low-battery guard uses the latest report.
- A4 full-width CUPS print and status-preflight print validated on roll.
- 203 DPI validated on hardware: a PDF with 40 mm QR codes printed at exact
  size and position through the CUPS queue.
- Multi-page A4 dry-run validated; sheet mode not hardware-validated.

Known limitations:

- Battery is event-driven (`1A 04`); there is no on-demand battery query.
  `1F 11 A7` is a consumable-ID query, not battery. The guard uses a cached
  report and proceeds with a warning when unknown.
- Multi-page hardware and A4 sheet mode are not yet validated.
- CUPS warns that PPD drivers are deprecated on macOS 27, but the queue works.
- USB data is unavailable on the tested unit.

## Likely next steps

1. Validate A4 sheet mode (`MediaType=Sheet`) with explicit permission.
2. Validate a two-page hardware print and the page-to-page motor-stop behavior.
3. Optional: persistent BLE monitor for reliable battery readings.
4. Optional: CUPS firmware fallback to raw raster for old firmware.
