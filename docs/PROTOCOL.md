# Phomemo A285M protocol reference

This is the protocol as implemented by the working macOS CLI in this
repository. It is based on:

- The M832 implementation in `vivier/phomemo-tools`
- Command constants found in the official Phomemo iOS app
- Live BLE experiments on an A285M with A4-width roll paper

Everything below was confirmed to print on the tested unit except where marked
**untested**.

## 1. Transports

### BLE (tested)

| Item | Value |
|---|---|
| Advertised name | `A285M` |
| Manufacturer data | `00 00` + 6-byte MAC |
| Service | `FF00` |
| Write characteristic | `FF02` (`write` + `writeWithoutResponse`) |
| Notify characteristic | `FF03` (`notify`) |
| MTU / max write | 509 bytes reported by macOS; printer limit is 182 bytes |

Data is written to `FF02`. Status and flow-control packets are notified on
`FF03`. No pairing or authentication is required for printing.

### BLE flow control (write requests, not credits)

The safe transport is **Write Request** (`withResponse`) with chunks of at
most the printer's advertised payload limit. On the tested A285M the limit
packet is `02 B6 00`, i.e. `0x00B6` = 182 bytes. The ATT response paces the
sender; no artificial delay is needed.

What `FF03` actually carries:

| Packet | Meaning |
|---|---|
| `01 01` | **write echo**, not a credit. The bridge emits it for each Write Command (`writeWithoutResponse`). It lags the sender and is not flow control. |
| `02 B6 00` | maximum write payload: 182 bytes |
| `1A 05 98` / `1A 05 99` | lid closed / lid open |
| `1A 06 89` / `1A 06 88` | paper present / paper absent |
| `1A 0F 0C` | motor stopped (print complete) |

Write Command is faster but unsafe for long jobs: at 182–244 bytes every
~20 ms the printer's ~100 KB bridge buffer overflows, the raster shifts, and
the next `GS v 0` may be misparsed. This matches the earlier failed runs where
the stop point moved between D03/D05/D06/D07. The definitive transport is
Write Request, which the M08F-family reference confirms is paced by the ATT
layer and tested clean at 430–525 KB.

Before printing, query the lid and paper state:

```text
1F 11 12   -> 1A 05 98 (closed) / 1A 05 99 (open)
1F 11 11   -> 1A 06 89 (present) / 1A 06 88 (absent)
```

Always check the lid first: paper state is unreliable with the lid open. The
CLI sends both queries, refuses to print if the lid is open or paper is absent,
then waits for `1A 0F 0C` before disconnecting.

A `1A 05 99` observed at the end of a failed density strip was a **lid-open
event**, not a buffer overflow. The strip printed through D07 and then the
lid sensor tripped. The current state on the tested unit is `1A 05 98`
(closed), `1A 06 89` (paper present).

The device also advertises HID (`1812`) and vendor service `AF30`; neither was
needed for printing.

### USB (M832 family; untested on A285M)

The M832 enumerates as STMicroelectronics VID:PID `0483:5740`, a CDC ACM
device, and also exposes a USB printer interface. The `phomemo-tools` M832
filter writes the same command stream to bulk OUT endpoint `0x02`. This should
be the fastest transport for full pages.

### Bluetooth SPP (M832 family; untested on A285M)

The M832 is reachable over RFCOMM channel 1. macOS can use
`IOBluetooth`/`/dev/cu.*` after pairing. This avoids BLE's small packets and is
likely much faster than BLE for A4.

## 2. Command space

Commands are raw bytes; there is no packet framing, checksum, or length
wrapper.

| Bytes | Purpose | Notes |
|---|---|---|
| `1B 40` | `ESC @` reset | Used at the start of the working job |
| `1F 11 8C 04` | model init (does not select 300 DPI) | App constant; included in the working job |
| `1F 11 0B` | continuous media | Roll paper |
| `1F 11 0A` | gap/label media | Seen in app table; untested |
| `1F 11 26` | black-mark media | Seen in app table; untested |
| `1F 11 02 xx` | density / heat | App table has `03`, `04`, `0D`; `08` worked |
| `1F 11 35 00` | raw raster | Used by this CLI |
| `1F 11 35 01` | compressed raster | LZO1X-1, 4096-byte blocks, 3-byte lengths |
| `1D 76 30 00` | `GS v 0` raster bit image | Standard ESC/POS |
| `1B 64 nn` | print and feed `nn` lines | `01` per page, `02` at end (roll) |
| `1F 11 11` | status query | Reply observed as `1A 06 89` |
| `1F 11 38` / `1F 11 40` | unknown | App table; not needed |
| `1F 11 3C 02` | unknown | App table; not needed |
| `1B 4E 17 xx` | unknown | App table; not needed |

## 3. Working job sequence (roll)

For each page:

```text
1B 40
1F 11 8C 04
1F 11 0B
1F 11 02 08
1F 11 35 00
1D 76 30 00 <bytesPerLine LE16> <lines LE16> <bitmap>
1B 64 01
```

After the last page:

```text
1B 64 02
1F 11 11
```

The reference M832 driver repeats the init header per page. The CLI sends one
job header, then one `GS v 0` raster block per page.

## 4. Raster format

`GS v 0` arguments:

```
1D 76 30 m xL xH yL yH <data>
```

- `m = 0x00` — normal, no scaling.
- `x` — number of **bytes per line**, little-endian 16-bit.
- `y` — number of **lines**, little-endian 16-bit.
- Data — `x * y` bytes, row-major, top row first.
- Bit order: MSB first. Bit 7 of the first byte is the leftmost dot.
- Bit value: `1` = black, `0` = white.
- There is no inversion in the protocol; invert your image before packing.

If the image is taller than 65535 lines, split it into multiple `GS v 0`
blocks. At 8 dots/mm that is 8.2 m of paper, so one block is normally enough.

### Width must match the paper

The A285M has an A4-width print head at 203 DPI (8 dots/mm). A4 is 1680 dots and 210
bytes per line. The CUPS driver and the CLI default to this width.

If you send a narrower raster, the printer centers it on the A4 head instead
of starting at the left edge. Use the full A4 width for normal jobs; the CLI's
`--width-mm` option exists only for intentionally narrow media.

The CLI uses `round(mm * 8)` dots and `ceil(dots / 8)` bytes per
line.

## 4a. Density levels (official mapping)

The Android SDK's `Nm/y.java` (`T0(int)`) builds the density sequence from
**two** commands:

```text
1F 11 02 <value>
1F 11 37 <heat>
```

The tested A285M responds to both. The official mapping is:

| UI level | `1F 11 02` | `1F 11 37` | Notes |
|---|---:|---:|---|
| default (0) | `00` | `64` (100) | printer default |
| light (1) | `01` | `64` | |
| medium (2) | `02` | `64` | |
| heavy / strong (3) | `04` | `64` | level 3 sends density 4 |
| veryheavy (4) | `04` | `96` (150) | density 4 plus extra heat |
| special (13) | `0D` (13) | `64` | "specific" preset |

Raw values `0...15` are accepted; values outside the table send
`1F 11 02 <value>` plus `1F 11 37 64`.

This replaces the earlier M832-style `1/2/4/8` guess. The app's internal enum
has `Light`, `Medium`, `Heavy`, `VeryHeavy`, and a special case; levels 3 and 4
share density value 4 but differ in the heat command.

## 5. Paper modes## 5. Paper modes

### Roll (tested)

- Header `1F 11 0B`.
- Send only the printed content height.
- Feed `1B 64 01` after each page and `1B 64 02` after the last page so the
  print clears the tear bar.
- The printer advances the paper while printing; the feed commands add a
  small margin.

### Cut sheets (untested)

The M832 driver treats A4/Letter as cut sheets:

- Pad the raster with blank lines to the full sheet length (2376 lines for A4
  at 8 dots/mm, 2235 for Letter).
- Do **not** send the `1B 64` feed commands.
- The printer ejects the sheet as a whole.

Black-mark paper uses `1F 11 26`; not tested.

## 6. BLE timing and chunking

The printer does not acknowledge individual ATT writes, so `writeWithoutResponse`
is the correct mode. `writeWithResponse` stalled in testing.

Observed behaviour:

- Write Request (`withResponse`) with 182-byte chunks is the safe transport;
  the ATT response paces the sender.
- Write Command (`withoutResponse`) is accepted but the bridge buffer
  (~100 KB) overflows on long jobs, causing shifted/truncated images.
- `01 01` on `FF03` is a write echo from the bridge, not a credit.
- The connect packet `02 B6 00` advertises the 182-byte payload limit.
- `1A 05 99` is a lid-open event, not a buffer error.
- Wait for `1A 0F 0C` (motor stopped) before disconnecting.

The official Android connector (`Dm/d.java`) matches this exactly:

- `f42380r = 182` packet size, updated from `02 B6 00`.
- `setWriteType(1)` = Write Request.
- The send thread waits for `onCharacteristicWrite` after every packet.
- `01 xx` packets add tokens; `1A 36 xx` sets the maximum packets per token
  (`xx == 1` is treated as 5).
- A 500 ms delay before the send thread starts.

The CLI does not need the token window because it waits for each write
callback, but the transport and packet size are identical.

The CLI uses:

- Write Request by default, 180-byte chunks, `FF03` preflight for lid/paper.
- `--write-command` for the unsafe Write Command fallback.
- `--chunk` to tune the chunk size (keep <= 182).

## 7. Status notifications

Notifications arrive on `FF03`. The official Android SDK parses them in
`Nm/z.java` (`a(byte[], int, y)`), and the A285M replies with the following:

| Notification | Meaning |
|---|---|
| `01 01` | Write echo (not a credit) |
| `02 B6 00` | Max write payload: 182 bytes |
| `1A 03 A8` / `1A 03 A9` | Temperature normal / overheated |
| `1A 04 <percent>` | Battery level. `0xA1`/`0xA2` mean 10%, `0xA3` means 3%; these are warning values |
| `1A 05 98` / `1A 05 99` | Lid closed / lid open |
| `1A 06 89` / `1A 06 88` | Paper present / paper absent |
| `1A 07 <major> <minor> <patch>` | Mainboard firmware version |
| `1A 08 <15 ASCII bytes>` | Serial number |
| `1A 09 <byte>` | Auto-power-off time (value × 5 minutes) |
| `1A 0F 0C` | Print complete (motor stopped) |
| `1A 1D 00` / `1A 1D 01` | Idle / busy |
| `1A 35 02` / `1A 35 <other>` | Charging / charge complete |
| `1A 3B 04 19 00 00 00` | Print parameters (7 bytes); the app uses it for grayscale/compression, double-DPI, and print-level flags |

Queries used by the CLI:

```text
1F 11 12   lid
1F 11 11   paper
1F 11 07   firmware
1F 11 09   serial
```

The printer sends battery (`1A 04`) as an event; there is no separate
on-demand battery query in the Android SDK. `1F 11 A7` is a consumable-ID
query (`1A 8F`), not battery.

The CLI's `status` command sends the four queries above and waits for the
replies. It also reports battery/charging if the printer sends an event during
that window. `a285m print` and the CUPS daemon use the latest battery report
for a conservative low-battery guard.

## 8. Compressed raster (official)

The A285M supports compressed raster. The command is:

```text
1F 11 35 01   compressed
1F 11 35 00   raw
```

The format is implemented in the official Android SDK and was confirmed
against the native library:

1. Build the full-page `GS v 0` header (8 bytes):
   `1D 76 30 00 <wL> <wH> <hL> <hH>`.
2. Split the bitmap data into **4096-byte chunks**.
3. Compress each chunk with **LZO1X-1**.
4. Prefix each compressed chunk with **3 bytes**:
   compressed length (16-bit little-endian) followed by `0x00`.
5. Concatenate the 8-byte header and all `[length][LZO]` blocks.

The printer decompresses until it has `width × height` bytes.

Android evidence:

- `com/quyin/printsdk/util/XNvUtil.java`: `L(byte[])` calls the native
  `minilzoCompress`.
- `libXNv.so`: `lzo1x_1_compress`, `lzo_init`, and the 3-byte length prefix.
- `Nm/y.java` `X0(byte[])`: keeps the first 8 bytes, compresses 4096-byte
  chunks, and concatenates them.
- `Nm/f.java`: sends `1F 11 35 01` immediately before the compressed raster.

Example from the CLI: a 16,789-byte raw test raster compressed to a 1,438-byte
job (1,354-byte compressed raster), about 12× smaller. This is why the official
app can print full A4 pages over BLE.

The CLI enables compression by default; `--no-compress` switches to the raw
256-row band path.

## 9. Minimal code outline## 9. Minimal code outline

```text
connect to BLE A285M
discover FF00
find FF02 (write) and FF03 (notify)
subscribe FF03
write:
  1B 40
  1F 11 8C 04
  1F 11 0B
  1F 11 02 08
  1F 11 35 00
  1D 76 30 00 <bpl LE16> <lines LE16> <packed 1-bit bitmap>
  1B 64 01
  1B 64 02
  1F 11 11
wait for print to finish
disconnect
```

## 10. Open questions

1. What are `1F 11 38`, `1F 11 40`, `1F 11 3C`, and `1B 4E 17`?
2. What other `1A xx` status subtypes exist beyond lid/paper/motor-stop?
3. Which command selects cut-sheet vs roll vs black-mark behaviour?
4. How are `1A xx` status bytes decoded (battery, cover, paper, temperature)?
5. Does the A285M expose USB CDC and SPP exactly like the M832?
6. What is the maximum reliable BLE chunk size and burst length?

## 11. External reference

The definitive reference for this A4 family is the **Phomemo M08F protocol
reference** by Paul Bütof / Passionate Bytes:

<https://github.com/PassionateBytes/phomemo-driver/blob/main/docs/m08f-protocol-reference.md>

It documents the same `1F 11 XX` query/event format, the lid/paper/motor-stop
events, Write Request pacing, and the 100 KB Write Command buffer overflow.
The A285M responses observed here (`1A 05 98`, `1A 06 89`, `1A 0F 0C`) match
that reference exactly.
