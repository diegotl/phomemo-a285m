# CLI usage

## Build

See the [build requirements](../README.md#build).

```sh
make
```

The binary is `build/a285m`. It embeds an `Info.plist` with a Bluetooth usage
description and is ad-hoc signed, so macOS can attribute the Bluetooth
permission request to it.

```sh
make install     # copies to /usr/local/bin/a285m
```

## First run

```sh
./build/a285m scan
```

macOS will ask for Bluetooth permission the first time. Allow it for `a285m`
(or for your terminal, depending on how the binary is launched). If you
accidentally denied it, re-enable it under **System Settings → Privacy &
Security → Bluetooth**.

## Status

```sh
./build/a285m status
```

Example:

```text
Model:    A285M
Serial:   <printer serial>
Firmware: 2.0.0
Battery:  100% (charging)
Lid:      closed
Paper:    present
```

Serial and firmware are queried directly (`1F 11 09` and `1F 11 07`).
Battery is different: the A285M reports `1A 04 <percent>` as an event and has
no on-demand battery query. `status` shows the battery when the printer sends
a report during the status window; otherwise it prints `unknown`.

The print path uses the latest battery report for a low-battery guard. The
default minimum is 10%; `--min-battery N` changes it, and `0` disables the
guard. Larger jobs raise the threshold automatically (20% for more than five
pages, 30% for more than fifteen). If the printer has not reported a battery
level, the job proceeds and logs that the level is unknown.

## Print text

```sh
./build/a285m print --text "Hello from macOS"
```

Multi-line text:

```sh
./build/a285m print --text $'Line one\nLine two\nLine three'
```

Read a text file:

```sh
./build/a285m print --file notes.txt
```

Read stdin:

```sh
echo "Hello" | ./build/a285m print -
```

## Print an image

```sh
./build/a285m print --image photo.jpg
./build/a285m print --image logo.png --dither
```

The image is scaled to the paper width. `--dither` enables Floyd–Steinberg
dithering; without it, pixels are thresholded at 50% luminance.

## Print a PDF

```sh
./build/a285m print --pdf invoice.pdf
```

Every page is rendered at 203 DPI (8 dots/mm) and scaled to the paper width. Multi-page
PDFs are sent as one job.

A4 raster pages are about 1.1 MB raw. The CLI compresses them by default, so
normal documents are practical over BLE. Use `--no-compress` only when
debugging the raster path.

## Choose paper width

The default is **210 mm (A4)**, matching the printer's A4 print head. The
CUPS driver is A4-only; the CLI keeps `--width-mm` for narrow media:

```sh
./build/a285m print --pdf invoice.pdf                 # A4, default
./build/a285m print --text "hi" --width-mm 80         # narrower roll
```

The raster width must match the loaded paper. A narrower raster is centered
on the A4 head.

## Dry run and preview

Build the byte stream without touching the printer:

```sh
./build/a285m print --text "test" --dry-run -o /tmp/a285m-job.bin
```

Write a PNG preview of the first raster page:

```sh
./build/a285m print --pdf invoice.pdf --dry-run \
  -o /tmp/a285m-job.bin --preview /tmp/a285m-preview.png
```

`--preview` is useful to check orientation and layout before spending paper.

## Density / thickness

The printer's "thickness" setting is a heat/density value sent as:

```text
1F 11 02 <value>
```

The CLI accepts either a name or a raw byte:

```sh
./build/a285m print --text "hi" --density light
./build/a285m print --text "hi" --density medium
./build/a285m print --text "hi" --density heavy
./build/a285m print --text "hi" --density veryheavy
./build/a285m print --text "hi" --density 6
```

The named aliases use the official Android SDK mapping:

| Name | Level | `1F 11 02` | `1F 11 37` |
|---|---:|---:|---:|
| default | 0 | 0 | 100 |
| light | 1 | 1 | 100 |
| medium | 2 | 2 | 100 |
| heavy / strong | 3 | 4 | 100 |
| veryheavy | 4 | 4 | 150 |
| special | 13 | 13 | 100 |

Raw `0`–`15` is also accepted. This replaces the earlier M832-style
1/2/4/8 mapping.

## Options

| Option | Default | Description |
|---|---|---|
| `--width-mm N` | `210` | Paper width in millimetres (A4) |
| `--min-battery N` | `10` | Refuse to print below N% battery; `0` disables |
| `--density LEVEL` | `0` | `default`, `light`, `medium`, `heavy`/`strong`, `veryheavy`, `special`, or raw `0`–`15` |
| `--no-compress` | off | Disable LZO compressed raster (`1F 11 35 01`) |
| `--paper MODE` | `roll` | `roll` or `sheet` |
| `--sheet-height N` | `2376` | Sheet height in dots for sheet mode (A4) |
| `--feed N` | `2` | Extra feed lines at the end of a roll job |
| `--dither` | off | Floyd–Steinberg dithering for images/PDFs |
| `--dry-run` | off | Build the job, do not connect |
| `-o, --output PATH` | `a285m-job.bin` | Output for `--dry-run` |
| `--preview PATH` | — | PNG preview of page 1 |
| `--device NAME` | `A285M` | BLE name substring to match |
| `--chunk N` | `180` | Bytes per BLE write (max 182) |
| `--write-command` | off | Use Write Command instead of Write Request (unsafe for long jobs) |
| `--wait N` | `30` | Seconds to wait for the motor-stop event after sending |
| `--timeout N` | `600` | Overall BLE timeout |
| `--scan-duration N` | `5` | Scan time for `scan` |
| `--font-size N` | `11` | Text size in points |
| `--margin N` | `16` | Text margin in dots |
| `-v, --verbose` | off | BLE progress and status notifications |
| `-h, --help` | — | Usage |

## Performance and reliability

The CLI uses **Write Request** (`withResponse`) with 180-byte chunks. The ATT
response paces the sender; the printer's 182-byte payload limit is advertised
in the `02 B6 00` connect packet. This is the same transport used by the
M08F-family reference driver and avoids the ~100 KB bridge buffer overflow
seen with Write Command.

- Keep `--chunk` at or below 182.
- Do not use `--write-command` for long jobs; it can overflow the bridge buffer
  and shift/truncate the image.
- The CLI queries lid and paper before printing and waits for `1A 0F 0C`
  (motor stopped) after sending.
- If the lid is open or paper is absent, the CLI aborts before sending data.
- If the latest battery report is below the guard threshold, the CLI aborts
  before sending data. The printer reports battery as an event, not on demand;
  if no report is available, the job proceeds and logs the unknown state.
- Raster is LZO-compressed by default, matching the official app. Full A4 pages
  are practical over BLE; use `--no-compress` only for debugging or if a
  firmware build lacks compressed support.

## Troubleshooting

### "Printer 'A285M' not found"

- Turn the printer on.
- Make sure it is not connected to another device (phone or the Phomemo app).
- Move the Mac closer.
- Run `./build/a285m scan --verbose` and check that `A285M` appears.

### "Printer disconnected before the job finished"

- Increase `--wait`.
- Keep `--chunk` at or below 182.
- Keep the printer close and powered.

### "Printer lid is open"

Close the lid firmly on both sides until it clicks. The CLI queries the lid
before printing and refuses to send data while `1A 05 99` is reported.

### "Printer reports no paper"

Load the paper until the roller grips it and the printer reports `1A 06 89`.
Paper state is unreliable with the lid open, so close the lid first.

### Nothing prints

- Check the lid and paper messages above.
- Check the raster width. A4 is the default; a narrower raster is centered on
  the A4 head, so use `--width-mm` only when that is intentional.
- Check that the thermal paper is loaded with the print side facing the head.
- Try a dry run and preview to confirm the raster is not blank.

### Text is upside down

The CLI's text, image, and PDF paths were verified upright with `--preview`.
If a particular input comes out inverted, please open an issue with the input
type and the preview PNG.

### Bluetooth permission

The binary has bundle id `dev.trevisa.a285m`. If macOS does not show a
permission prompt, run it once from Terminal and check **System Settings →
Privacy & Security → Bluetooth**. You may need to remove and re-add the entry
after rebuilding, because ad-hoc signatures change.
