# Findings — Phomemo A285M

Date of investigation: 2026-12-11.

This document records the full investigation: what the device is, what the
official app does, how the BLE link was found, the protocol evidence, and the
print experiments. The protocol reference lives in `PROTOCOL.md`.

## 1. The device

The A285M is a portable direct-thermal printer in the Phomemo M832 family. It
uses thermal paper (no ink) and prints black only. The vendor spec says
300 DPI, but the print head places 8 dots per mm (203 DPI); see section 10.

Official specifications (from the Phomemo troubleshooting PDF and product
listings):

| Field | Value |
|---|---|
| Dimensions | 265 × 78 × 45 mm |
| Weight | ~690 g |
| Resolution | 300 DPI (vendor claim; measured 203 DPI, see section 10) |
| Print width | up to 216 mm |
| Paper | A4, US Letter, rolls 53/80/110/210/216 mm |
| Paper types | single sheets, roll, fan-fold with black marks |
| Battery | 2600 mAh |
| Charging | ~3 h at 5 V / 2 A |
| Pages per charge | ~200 single pages at 5% coverage |
| Connectivity | Bluetooth + USB |
| App | "Phomemo" (iOS/Android) |
| Driver page | `a285m.labelife.cc` (Windows, Windows ARM, macOS, Linux, ChromeOS) |

The same hardware is sold under other brand names, including **TATTMUSE
A285M** and **Aken A285M**. Phomemo's own help site groups "M832 & A285M" in
the same articles. The A281M/A282M/A285M are described by Phomemo as "shell
replacement models, fully consistent functionality".

The tested unit reported:

| Field | Value |
|---|---|
| Bluetooth name | `A285M` |
| Firmware | `2.0.0` |
| App's internal connect mode | `101` |

This information came from the app's preferences
(`kLastConnectedPrinterInfo` / `CurrentDeviceSn`) and from the BLE
advertisement (manufacturer data starts with `00 00`).

## 2. The official app

On this Mac the app is the iPad app installed through PlayCover:

```
/Applications/Phomemo.app/Wrapper/Phomemo.app/Phomemo
```

- Bundle identifier: `com.quyin8.phomemo`
- Vendor: Quyin / Phomemo
- App version observed: `4.2.0`
- Architecture: arm64
- Size: ~62 MB main binary
- Frameworks include PDFium, Firebase, Facebook SDK, OCR, Sensors Analytics.
  No separate printer SDK framework: the printer code is linked into the main
  binary.

The app contains a model table near the `Swift` string table. Relevant entries:

```
A285M
A285M-Q672
A285M Pro        (internal model: M832)
A285D            (internal model: M832)
M832
M832T
M832D-Q769
```

So the app itself treats the A285M and M832 as one platform. This matches the
specs and the shared help articles.

### Command constants found in the app binary

The app builds print jobs from `[UInt8]` command tables. Searching the raw
Mach-O for command-like byte sequences found the same primitives used by the
open-source M832 driver:

| Bytes | Observed at | Meaning |
|---|---|---|
| `1F 11 0B` | `0x37F9BE0`, `0x37F9C40`, ... | continuous media |
| `1F 11 26` | `0x37F9C10`, `0x380C078`, ... | black-mark media |
| `1F 11 02 03` / `1F 11 02 0D` | `0x380BF10`, `0x380CC80` | density presets (inferred) |
| `1F 11 35 00` | `0x3809B60` | raw raster |
| `1F 11 35 01` | `0x3809BC0` | compressed raster |
| `1F 11 8C 04` | `0x37F9DC0` | model init (inferred; does not select 300 DPI) |
| `1F 11 11` | `0x38270A0` | status query |
| `1D 76 30` | `0x2D665D0` (data), `0x206DB1C` (code) | `GS v 0` raster |
| `1B 64 02` | `0x380C010`, ... | feed |

The app also has tables for `1F 11 38`, `1F 11 40`, `1F 11 3C 02`,
`1F 11 8C 03`, and `1B 4E 17 xx`, but those were not required for the test
print. They may select speed, paper mode, or model-specific behaviour.

### Density / thickness

The app's "Thickness" setting is the `1F 11 02 xx` heat/density command. The
app binary contains tables for `0x03`, `0x04`, and `0x0D`. The English
localization has labels `Light`, `Medium`, `Heavy`, and `strong`, and the
internal enum cases are `Light`, `Medium`, `Heavy`, `VeryHeavy`, plus
`SpecificP1000`. The public M832 driver exposes Light=1, Medium=2, Dark=4,
plus Default. The exact A285M app mapping has not been confirmed; see
`PROTOCOL.md` for the current named aliases.

A class named `YPrinterCommandLogger` exists in the binary and has
`sendHexLimit` / `receiveHexLimit` fields, confirming the app rate-limits BLE
writes and logs hex traffic. The logger did not write a usable log file in the
release build.

## 3. Online research

The key public reference is **`vivier/phomemo-tools`**, a CUPS driver for
Phomemo printers. It includes `cups/filter/rastertopm832.py`, which documents
and implements the M832 protocol:

- USB VID:PID `0483:5740`, bulk OUT endpoint `0x02`
- `1F 11 xx` command space
- `GS v 0` raster blocks, MSB first, 1 = black
- roll mode: `1F 11 0B`, feed with `1B 64 01` per page and `1B 64 02` at end
- sheet mode: pad to full sheet length, no feed

The README of `vivier/phomemo-tools` also shows the M832 is exposed over
Bluetooth SPP (RFCOMM channel 1), which is relevant for a future fast
transport.

`mitchelloharawild/phomemo-protocol` covers the M110 and M02 families, not the
M832, but confirms the general Phomemo command style. A Thai write-up on
reverse-engineering a BLE label printer (`linuxthai.org/article/ble-label-printer-btsnoop`)
shows the same `1F 11` status family and the ESC/POS `1B 40` reset +
`1D 76 30` raster pattern.

## 4. BLE discovery

A small CoreBluetooth probe was built and run against the powered-on printer.
The advertisement contained:

```
Local name:      A285M
Manufacturer:    00 00 <six-byte device address>
Service UUIDs:   1812 (HID), AF30
Connectable:     yes
```

After connecting and discovering services:

```
SERVICE 180A   (Device Information)
SERVICE FF00   (vendor)
  CHAR FF02    props = 0x0C  (write + write without response)
  CHAR FF03    props = 0x10  (notify)
```

This is the classic Phomemo BLE transport: write data to `FF02`, receive
status on `FF03`.

Notes:

- Connecting made the printer beep twice. That is normal.
- `writeWithoutResponse` works for bulk data. A first attempt with
  `withResponse` never received the per-write callback, so the printer does not
  acknowledge each ATT write.
- The printer sends `01 01` and `02 B6 00` shortly after subscribing to
  `FF03`. `02 B6 00` is a **transfer limit**: `0x00B6` = 182 bytes. It is not
  battery data. The printer sends another `01 01` after each accepted write.
- A status query `1F 11 11` produced `1A 06 89` and, on another occasion,
  `1A 3B 04 19 00 00 00`.
- After a successful print the printer sent `1A 0F 0C`.
- The `1A 3B 04 19` value is consistent with a paper width of 104.9 mm
  (`0x0419` = 1049), i.e. a 110 mm roll. This was a useful clue.

## 5. Print experiments

All experiments used the BLE `FF02`/`FF03` transport, `writeWithoutResponse`,
chunked writes, and a short text raster. The raster was generated at 300 DPI
(later found to be wrong; the head is 203 DPI)
with MSB-first bit order and 1 = black.

### Attempt 1 — M832 sequence at 50 mm

```
1F 11 0B
1F 11 02 08
1F 11 35 00
1D 76 30 00 4A 00 6E 00 <bitmap>
1B 64 01
1B 64 02
1F 11 11
```

Width: 591 dots (74 bytes/line), height 110 lines.

Result: **nothing**.

### Attempt 2 — plain ESC/POS at 50 mm

```
1B 40
1D 76 30 00 4A 00 6E 00 <bitmap>
1B 64 03
```

Width: 591 dots (74 bytes/line), height 110 lines.

Result: **beep/noise only**, no legible print.

### Attempt 3 — full init at 110 mm

```
1B 40
1F 11 8C 04
1F 11 0B
1F 11 02 08
1F 11 35 00
1D 76 30 00 A3 00 C8 00 <bitmap>   ; 163 bytes/line, 200 lines
1B 64 01
1B 64 02
1F 11 11
```

Width: 1304 dots (163 bytes/line), height 200 lines.

Result: **printed correctly**. The printer also sent `1A 06 89` during the job
and `1A 0F 0C` at the end.

### Interpretation

The failed attempts were 50 mm wide. The A285M's minimum supported roll is
53 mm, and the detected paper width is ~105 mm printable (110 mm roll). The
firmware appears to reject or ignore a raster whose width does not match the
loaded paper. The successful job used the full 110 mm width.

The other variables (ESC @, `1F 11 8C 04`, density, raw mode, feed) were
included in the successful job but were not individually isolated. They are
all present in the app's own command table, so keeping them is safe.

## 5a. BLE transport and the real cause of the D07 stop

The app class `XSendDataManager` (Swift, no Objective-C methods) contains the
send state. Its instance variables include:

```
_credit, creditTotalBT, _creditTotal, lockTotal
isSending, limitLength, convertDataQueue, taskSendQueue
diagTokenCount, diagTokenGrantedSum, diagTokenGaps
diagConnGot0x02, diagConnLimitAtConnect, diagFwLimitLast
diagAckPageNo, diagPageHeadBypass, diagPendingHeadBypass
diagPageMinCredit, diagPageNo, diagPageTotal
```

It is tempting to read this as a credit/token protocol, but the definitive
M08F-family protocol reference and the live A285M responses show otherwise:

- `02 B6 00` on `FF03` advertises the maximum write payload: `0x00B6` = 182
  bytes.
- `01 01` on `FF03` is a **write echo** from the BLE bridge. It is emitted for
  Write Command (`writeWithoutResponse`) and lags the sender; it is not a
  credit and cannot be used for flow control.
- The safe transport is **Write Request** (`withResponse`) with ≤182-byte
  chunks. The ATT response paces the sender; no artificial delay is needed.
- Write Command is accepted but the bridge's ~100 KB buffer overflows on long
  jobs. This is what produced the earlier shifted/truncated strips.

The `1A 05 99` seen after D07 was not a buffer error. It is a **lid-open
event**. The strip had already printed through D07 when the lid sensor
tripped. The printer's current state queries return `1A 05 98` (lid closed)
and `1A 06 89` (paper present). The 96 KB QR and the 107 KB strip difference
was a red herring: the stop was a physical lid event, not a buffer ceiling.

The M08F-family reference also documents:

| Event | Meaning |
|---|---|
| `1A 05 98` / `1A 05 99` | lid closed / lid open |
| `1A 06 89` / `1A 06 88` | paper present / paper absent |
| `1A 0F 0C` | motor stopped / print complete |

The CLI now uses Write Request, queries lid and paper before printing, aborts
with a clear message if either is wrong, and waits for `1A 0F 0C` before
disconnecting.

## 5b. Android APK confirmation (4.2.1)

The official Android app (`com.quyin.phomemo.apk`, 4.2.1, from the APKPure
XAPK) was decompiled with jadx. It confirms the final implementation:

### BLE send loop — `Dm/d.java`

- Packet size field `f42380r = 182`, updated from the connect packet
  `02 B6 00`.
- `BluetoothGattCharacteristic.setWriteType(1)` — **Write Request**.
- The send thread waits for `onCharacteristicWrite` after **every** packet.
- `01 xx` packets add token counts; `1A 36 xx` sets the maximum packets per
  token (`xx == 1` is treated as 5).
- A 500 ms delay before the send thread starts.

This is the same transport the CLI uses: Write Request, 182-byte packets,
wait for the ATT callback.

### Density — `Nm/y.java` `T0(int)`

The density sequence is two commands:

```text
1F 11 02 <value>
1F 11 37 <heat>
```

Official mapping:

| UI level | `1F 11 02` | `1F 11 37` |
|---|---:|---:|
| default (0) | 0 | 100 |
| light (1) | 1 | 100 |
| medium (2) | 2 | 100 |
| heavy/strong (3) | 4 | 100 |
| veryheavy (4) | 4 | 150 |
| special (13) | 13 | 100 |

This replaces the earlier M832-style 1/2/4/8 guess.

### Compression — `XNvUtil.java` + `libXNv.so`

- `1F 11 35 01` enables compressed raster; `1F 11 35 00` is raw.
- `XNvUtil.L(byte[])` calls `minilzoCompress`.
- `libXNv.so` uses `lzo1x_1_compress` and prefixes each compressed block with
  a 3-byte length (16-bit LE + zero).
- `Nm/y.java` `X0(byte[])` keeps the 8-byte `GS v 0` header, splits the bitmap
  data into **4096-byte chunks**, LZO-compresses each, and concatenates them.
- `Nm/f.java` sends `1F 11 35 01` before the compressed raster.

A 16,789-byte raw test raster compressed to a 1,438-byte job, and printed
correctly on hardware. This is the definitive compression path.

## 6. What this means for custom software

Yes, a custom driver is practical:

- The transport is a simple GATT write characteristic.
- The command set is the documented M832 `1F 11` family plus ESC/POS
  `GS v 0`.
- No authentication, encryption, or per-job handshake was required.
- The only hard constraint found so far is that the raster width must match
  the loaded paper.

For a production driver, the main issues are throughput and paper handling:

- Compressed raster is decoded: `1F 11 35 01`, LZO1X-1, 4096-byte blocks,
  3-byte lengths. The CLI uses it by default.
- Cut-sheet mode needs full-page padding and different feed behaviour.
- The CLI decodes lid, paper, motor-stop, battery, firmware, and serial
  status. Battery arrives as an unsolicited event.

## 7. References

- `vivier/phomemo-tools` — CUPS driver and M832 protocol implementation:
  <https://github.com/vivier/phomemo-tools>
- `mitchelloharawild/phomemo-protocol` — Phomemo protocol library for other
  families: <https://github.com/mitchelloharawild/phomemo-protocol>
- Phomemo A285M troubleshooting PDF:
  <https://m.media-amazon.com/images/I/61ysgvhMSXL.pdf>
- Phomemo A285M quick start guide:
  <https://m.media-amazon.com/images/I/B1gsw+50P0L.pdf>
- Phomemo driver page: <https://a285m.labelife.cc/>
- Phomemo support: <https://help.phomemo.com/portal/en/kb/phomemo>
- Phomemo M08F protocol reference (definitive for this A4 family):
  <https://github.com/PassionateBytes/phomemo-driver/blob/main/docs/m08f-protocol-reference.md>
- Phomemo Android 4.2.1 APK (decompiled):
  `Dm/d.java`, `Nm/y.java`, `Nm/z.java`, `XNvUtil.java`, `libXNv.so`.
- LinuxThai BLE printer btsnoop write-up:
  <https://www.linuxthai.org/article/ble-label-printer-btsnoop>

## 8. Final validation on hardware

After the Android APK confirmed the transport, density, and compression
formats, the following were printed on the tested A285M:

- A full density strip from D00 to D15, complete.
- A LZO-compressed text job ("Compressed OK").
- The official six-level strip: default, light, medium, heavy, veryheavy,
  special. All six printed.

The BLE path now uses Write Request, 182-byte packets, lid/paper preflight,
and waits for `1A 0F 0C` before disconnecting. The earlier D07 stop was a
`1A 05 99` lid event, not a buffer overflow.

The CLI defaults to compressed raster. `--no-compress` uses the raw 256-row
band path. `--official` prints the six official density levels.

The early protocol work used a narrow 110 mm test roll. The final CLI default
and the CUPS driver target the printer's A4 width: 210 mm, 1680 dots at
203 DPI (8 dots/mm).

### Status queries

The Android SDK's `Nm/z.java` parser and `Nm/y.java` command builder gave the
final mapping:

- `1F 11 07` -> `1A 07 <major> <minor> <patch>`: mainboard firmware.
- `1F 11 09` -> `1A 08 <15 ASCII bytes>`: serial number.
- `1F 11 12` -> `1A 05`: lid.
- `1F 11 11` -> `1A 06`: paper.
- `1A 04 <percent>`: battery. It is an unsolicited event; there is no
  on-demand battery query. `1F 11 A7` is a consumable-ID query, not battery.
- `1A 35 02`: charging; other values: charge complete.
- `1A 03 A8/A9`: temperature normal/overheated.
- `1A 1D 00/01`: idle/busy.

The CLI's `status` command and the CUPS daemon now use these. Battery remains
best-effort because the printer only reports it as an event.

## 9. CUPS driver

The CUPS driver uses a user-session daemon rather than talking to Bluetooth
from CUPS itself. CUPS filters and backends run as system users (`_lp` and
`_cups`), which cannot hold the logged-in user's Bluetooth TCC permission.

Architecture:

- `rastertoa285m` CUPS filter: CUPS raster -> A285M protocol.
- `a285m` CUPS backend: forwards the protocol stream to 127.0.0.1:9100.
- `a285m daemon` LaunchAgent: owns CoreBluetooth, preflight, pacing, and the
  motor-stop wait. Installed as a tiny app bundle so TCC can attribute the
  Bluetooth permission reliably.

The PPD exposes the official density levels, one A4 page size (210 x 297 mm),
roll or sheet media, and auto-crop. Auto-crop removes leading and trailing
white rows (keeping a 2 mm top margin) so a short document on a roll does not
feed a full 297 mm page.

One macOS-specific issue was found during validation: the CUPS scheduler
sandboxes child processes and denies `/opt/homebrew`. A dynamically linked
`liblzo2` made `cups-deviced` abort with `Library not loaded ... blocked by
sandbox`. Linking `/opt/homebrew/lib/liblzo2.a` statically removed the runtime
dependency and fixed both device discovery and the filter.

One CUPS detail was initially missed: Boolean PPD options are passed to
filters as bare tokens, not `name=value` pairs. `AutoCrop=True` becomes
`AutoCrop`, and `AutoCrop=False` becomes `noAutoCrop`. The filter now parses
`Name`, `noName`, and `Name=value`.

Hardware validation:

- An A4-width test page printed through `lp` on an A4 roll. The full-width bar
  reached both edges and auto-crop printed a short strip instead of a full
  297 mm page. This was at the wrong 300 DPI; see section 10.
- A two-page A4 PDF passed through the full scheduler/filter/backend chain in
  dry-run mode and produced two pages in one job.
- A long multi-page hardware print has not yet been validated.

## 10. Resolution correction: 203 DPI, not 300

The driver first assumed the vendor's 300 DPI. On 2026-12-12 an A4 PDF with
two 40 mm QR codes, centered on the page, printed wrong through CUPS. The
filter output was correct: 2480 dots wide, QR codes at 59.5–99.5 mm and
111.4–150.5 mm. On paper, the QR codes measured about 59 mm, the first started
84 mm from the left edge, and only 49 mm of the second was visible.

Those numbers fit 8 dots per mm: 473 dots = 59 mm, and 703 dots = 87.9 mm from
the head origin, about 4 mm left of the paper edge. A calibration strip
confirmed it. A ruler drawn at 8 dots/mm matched a real ruler (5 mm marks).
The 300 DPI ruler's marks came out 7.4 mm apart, and a 320-dot square measured
40 × 40 mm. The job used the normal header, including `1F 11 8C 04`, so that
command does not select 300 DPI.

The earlier "full-width bar reached both edges" check could not catch this. A
2480-dot bar at 8 dots/mm is 310 mm long and still fills a 210 mm page; the
printer drops dots past the head.

The driver now uses 203 DPI everywhere: the PPD `HWResolution` is 203, the CLI
renders at 203.2 DPI (8 dots/mm), A4 is 1680 dots (210 bytes) wide, and an A4
sheet is 2376 rows.

Hardware check (same day): the same PDF printed through the CUPS queue at
203 DPI. Both QR codes measured 40 × 40 mm, the second was fully visible, and
the left and right gaps both matched the expected 59.5 mm. The 1680-dot raster
lines up with the A4 paper with no horizontal correction. Whether `1F 11 8C 03` or another setting gives a
true 300 DPI mode is untested.
