# CUPS driver

The CUPS driver adds a normal macOS print queue for the A285M. Applications
print through the standard dialog or `lp`, and the driver produces the same
BLE protocol as the command-line tool.

The tested A285M does **not** expose a USB data interface. Its USB-C port
charges only, so the driver uses Bluetooth LE.

The queue is A4-only: 210 x 297 mm. Use the `Media Type` option to choose
whether that A4 page is on a roll or on a sheet.

## Why a daemon?

CUPS runs filters and backends as system users (`_lp` and `_cups`). Those
processes cannot hold the Bluetooth permission that belongs to the logged-in
user. The driver therefore has four small pieces:

```text
application / lp
       |
       v
CUPS raster filter        /usr/libexec/cups/filter/rastertoa285m
       |                  CUPS raster -> A285M protocol (LZO, 4096-byte blocks)
       v
CUPS backend              /usr/libexec/cups/backend/a285m
       |                  forwards the job to 127.0.0.1:9100
       v
user LaunchAgent          /usr/local/libexec/a285m/A285M.app
       |                  owns CoreBluetooth, preflight, pacing, motor-stop wait
       v
Phomemo A285M
```

Only the daemon needs Bluetooth permission. CUPS never touches CoreBluetooth.

## Requirements

- [Build requirements](../README.md#build)
- Administrator access to install the CUPS queue
- An A285M visible over BLE (the driver scans for the name `A285M`)

## Build and install

```sh
make all cups
sudo ./cups/install.sh
```

The installer:

1. installs `a285m` in `/usr/local/bin`
2. installs the filter, backend, and PPD
3. installs a LaunchAgent for the current user
4. creates the CUPS queue `Phomemo_A285M`
5. registers the loopback socket with launchd for on-demand startup

The A4 queue stays available in the macOS Print dialog. When a job arrives,
launchd starts the daemon. The daemon exits after 60 seconds without a
connection. macOS may still list the LaunchAgent in Background Items.

On the first job, macOS may ask for Bluetooth permission for **a285m**.
Approve it in **System Settings > Privacy & Security > Bluetooth**.

## Print

```sh
# A4 roll or sheet: the page is already A4
lp -d Phomemo_A285M -o fit-to-page invoice.pdf

# Explicitly select sheet mode (no roll feed)
lp -d Phomemo_A285M -o MediaType=Sheet -o fit-to-page invoice.pdf

# Keep the full A4 length on a roll instead of trimming blank rows
lp -d Phomemo_A285M -o MediaType=Roll -o AutoCrop=False page.pdf

# Text and images work through the normal CUPS filters
lp -d Phomemo_A285M -o fit-to-page notes.txt
lp -d Phomemo_A285M -o fit-to-page photo.jpg
```

To make it the default printer:

```sh
lpoptions -d Phomemo_A285M
```

## Paper and auto-crop

The PPD has one paper size: **A4, 210 x 297 mm**. The `Media Type` option
selects how that page is supplied:

- **Roll**: continuous A4-width roll paper. The filter feeds two lines after
  each page.
- **Sheet**: one A4 sheet per page. The filter does not add a roll feed.

### What Auto-crop does

CUPS always gives the filter a full A4-height raster (2374 rows at 203 DPI),
even when the page contains only a short note at the top.

On roll paper, printing all 2374 rows would feed a full 297 mm for a page that
may only need 40 mm. `AutoCrop=True` (the default) makes the filter:

1. find the first and last raster rows that contain any black pixels;
2. keep a small 2 mm margin above the first printed row;
3. send only that vertical band to the printer, with a reduced `GS v 0`
   height.

It does not change the width or the horizontal position. It also removes the
blank top and bottom margins that CUPS adds when it centers a `fit-to-page`
document, so the printed content starts near the top of the roll.

Cropping is automatically disabled for `MediaType=Sheet`: a sheet is a fixed
physical page, so the full A4 area is sent. Set `AutoCrop=False` on a roll if
you want the exact A4 page position and length.

## Battery and firmware

The daemon queries the printer's firmware and serial number during each
job's preflight. It logs them in `~/Library/Logs/a285m-daemon.log`:

```text
printer: firmware 2.0.0, serial <printer serial>, battery 87%, not charging
```

The same values are available from the CLI:

```sh
a285m status
```

### Battery guard

The daemon caches the latest battery report and uses it to hold jobs:

- default minimum: 10%
- more than five pages: 20%
- more than fifteen pages: 30%
- a cached battery at or below 10% also blocks when it is the only value

Jobs below the threshold fail with a `battery` error and are retried by CUPS.
The message in the CUPS log says to connect the charger. `--min-battery N`
changes the daemon's minimum; `0` disables the guard.

**Important:** the A285M has no on-demand battery query. It sends
`1A 04 <percent>` as an event. The daemon can use a report up to five minutes
old while the same process is running. The cache clears when it exits.
If the printer has not reported a level, the job proceeds and logs that the
battery is unknown. The battery guard therefore works
best after the printer reports a level during a charge-state change or a job.

### Firmware compatibility

The firmware version is reported and logged. Firmware older than the tested
`2.0.0` gets a warning in the daemon log. The raster path is compressed by
default; if a future/older firmware does not support it, use the CLI with
`--no-compress` or update the firmware. Firmware details are also available in
`a285m status`.

## Using the macOS print dialog

The **Paper Size** popup now contains only **A4 (210 x 297 mm)**. The queue
default is also A4, so the previous "Other 210 by 297 mm" document size maps to
the supported A4 page.

The options we expose are under **Printer Options**:

- **Media Type**: Roll or Sheet
- **Print Density**: Default, Light, Medium, Heavy, Very Heavy, Special
- **Auto-crop to Content**: On/Off (roll only)
- **Rendering**: Sharp (text, QR codes, line art) or Photo (dithered shading)

Paper Size is defined by the PPD. The top-level panes (Copies, Pages, Paper
Size, Orientation, Scaling, Layout, Paper Handling, Printer Options, Printer
Info) are controlled by macOS; we can add, remove, or rename the choices
inside Paper Size and Printer Options, but not add arbitrary top-level panes.

For A4 documents no scaling is needed. For US Letter or other sizes, expand
**Paper Handling** and enable **Scale to fit paper size**.

## Options

| PPD option | Values | Default | Meaning |
|---|---|---|---|
| `PageSize` | `A4` | `A4` | 210 x 297 mm media |
| `Density` | `Default`, `Light`, `Medium`, `Heavy`, `VeryHeavy`, `Special` | `Default` | Official A285M density sequence |
| `MediaType` | `Roll`, `Sheet` | `Roll` | Roll feeds between pages; sheet does not |
| `AutoCrop` | `True`, `False` | `True` | Trim leading/trailing white rows on roll paper |
| `Rendering` | `Sharp`, `Photo` | `Sharp` | 50% threshold, or Floyd–Steinberg dithering |

Show the queue's options:

```sh
lpoptions -p Phomemo_A285M -l
```

### Rendering

The PPD asks CUPS for 8-bit grayscale (`ColorModel=Gray`), and the filter
converts it to 1-bit itself. Do not switch back to CUPS 1-bit output: CUPS
halftones the grey, anti-aliased edges of scaled images, which prints QR codes
and barcodes with speckled edges and stray dots.

- `Rendering=Sharp` (default) sets each pixel black below 50% luminance and
  white otherwise. Edges stay clean; grey areas become solid black or white.
- `Rendering=Photo` uses Floyd–Steinberg dithering to approximate shading.

```sh
lp -d Phomemo_A285M -o Rendering=Photo photo.jpg
```

The filter still accepts the older `Dither=fs` option and still reads 1-bit
raster input.

The named density values map to the official two-command sequence:

| Name | `1F 11 02` | `1F 11 37` |
|---|---:|---:|
| Default | 0 | 100 |
| Light | 1 | 100 |
| Medium | 2 | 100 |
| Heavy | 4 | 100 |
| VeryHeavy | 4 | 150 |
| Special | 13 | 100 |

## Validated on hardware

- The queue was installed with `lpadmin` and the PPD reports a single
  `iso_a4_210x297mm` media size.
- An A4-width test page printed through `lp` on an A4 roll: the full-width
  top bar reached both edges and auto-crop used a short strip instead of a
  full 297 mm page. This ran at the old, wrong 300 DPI setting, which scaled
  content by 1.48 and cut off the right side; see `FINDINGS.md` section 10.
- The daemon held the Bluetooth permission in the user session, performed the
  lid/paper preflight, and reported completion only after `1A 0F 0C`.
- Firmware and serial queries were verified on hardware (firmware `2.0.0`
  and a serial response to the `1A 08` status packet).
- A real A4 roll job through the new status preflight completed correctly:
  the daemon logged firmware/serial, warned that battery was unknown, and
  printed the page normally.
- A two-page A4 PDF was exercised through the scheduler and filter with the
  daemon in dry-run mode. The filter produced two raster pages in one job
  (one job header, two `GS v 0` blocks).
- `lpinfo -v` lists `direct a285m:/` after installation.

CUPS encodes a Boolean PPD option as a bare token: `AutoCrop` for true and
`noAutoCrop` for false. It does not pass `AutoCrop=True` or
`AutoCrop=False` as `name=value` pairs. The filter parses both the bare tokens
and the normal `name=value` form.

CUPS runs child processes in a sandbox that denies the Homebrew prefix. The
first build linked `liblzo2` dynamically and the backend crashed in
`cups-deviced` with "Library not loaded: /opt/homebrew/... (blocked by
sandbox)". The Makefile now links `liblzo2.a` statically, so the filter and
backend load no Homebrew libraries at runtime.

## Architecture details

- Raster resolution: 203 DPI (8 dots/mm). The vendor spec says 300 DPI; see
  `FINDINGS.md` section 10.
- A4 width: 210 mm = 1678 dots from CUPS, padded to 210 bytes (1680 dots) per
  raster row.
- A4 height: 297 mm = 2374 dots from CUPS, reduced by auto-crop on roll paper.
- Compression: `1F 11 35 01`, 8-byte `GS v 0` header, 4096-byte LZO1X-1
  blocks, each prefixed by a 3-byte length.
- The daemon performs the lid/paper preflight and waits for `1A 0F 0C`
  (motor stopped) before reporting success to CUPS.
- A job is accepted only if it ends with the `1F 11 11` status query, which
  catches truncated spool data before the motor starts.
- launchd holds the listener on `127.0.0.1:9100` for the user LaunchAgent.

## Status and logs

```sh
lpstat -p Phomemo_A285M
lpstat -o
lpoptions -p Phomemo_A285M -l
tail -f ~/Library/Logs/a285m-daemon.log
sudo tail -f /var/log/cups/error_log
```

The backend reports printer conditions to CUPS:

- lid open -> `cover-open`, job retried
- no paper -> `media-empty`, job retried
- printer off/out of range -> `offline`, job retried
- Bluetooth permission denied -> job fails with an explanatory message
- motor-stop timeout -> job fails

## Troubleshooting

### The queue reports "offline" or jobs stay queued

```sh
launchctl print gui/$(id -u)/com.phomemo.a285m.daemon
tail -n 50 ~/Library/Logs/a285m-daemon.log
```

Make sure the printer is on and not connected to the phone app. The A285M
accepts one BLE connection at a time.

### "Bluetooth permission denied"

Open **System Settings > Privacy & Security > Bluetooth**, enable **a285m**,
then retry the job in the macOS print queue.

Rebuilding the ad-hoc-signed app can cause macOS to ask again. This is
expected for local development builds.

### The loopback listener is missing

```sh
launchctl print gui/$(id -u)/com.phomemo.a285m.daemon
sudo lsof -nP -iTCP:9100 -sTCP:LISTEN
```

The service may be idle while launchd owns the listener. If the agent is
unloaded, bootstrap its plist from your user session.

### Jobs print but nothing appears

- Check the lid and paper sensors; the daemon aborts on `1A 05 99` or
  `1A 06 88`.
- Verify the filter and backend are installed and executable:

```sh
ls -l /usr/libexec/cups/filter/rastertoa285m
ls -l /usr/libexec/cups/backend/a285m
```

- Check `/var/log/cups/error_log` for filter errors.

### Build fails because LZO is missing

```sh
brew install lzo
```

The build needs `liblzo2.a`; the installed filter statically links it and has
no runtime Homebrew dependency.

### Remove the driver

If you installed the `.pkg`, download **Source code (zip)** from the
[release you installed](https://github.com/diegotl/phomemo-a285m/releases) and
unzip it. If you built from source, use your existing checkout. In Terminal,
run the script from that folder as the macOS user whose printer was set up.

```sh
sudo ./cups/uninstall.sh
```

For a `.pkg` installation, you can also remove the installer receipt after
the script finishes.

```sh
sudo pkgutil --forget dev.trevisa.a285m.installer
```

You can remove the `a285m` entry in **System Settings → Privacy & Security →
Bluetooth** to clear its Bluetooth permission.

## License note

See the [license note](../README.md#license) for the project's source license
and the LZO dependency used in compiled builds.

## Limitations

- One BLE job at a time; CUPS serializes jobs for the queue.
- A4 media only in the PPD: 210 x 297 mm.
- Multi-page jobs have been verified through the scheduler in dry-run mode;
  a long multi-page hardware print has not yet been validated.
- Sheet mode is plumbed through but has not been validated on hardware.
- The printer reports battery only as an event; there is no on-demand query.
  The battery guard uses the most recent report and cannot guarantee a fresh
  reading for the very first job after a long idle period.
- USB is not available on the tested unit; the BLE bridge is the supported
  transport.
