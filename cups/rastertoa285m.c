/*
 * CUPS raster filter for the Phomemo A285M.
 *
 * Reads a CUPS raster stream from stdin, converts each page to the A285M's
 * 1-bit LZO-compressed raster protocol, and writes the command stream to
 * stdout. The CUPS backend forwards it to the user-session BLE daemon.
 *
 * Protocol details (confirmed against the official Android SDK):
 *   ESC @
 *   1F 11 8C 04          model init
 *   1F 11 0B             continuous media
 *   1F 11 02 <value>     density
 *   1F 11 37 <heat>      heat
 *   1F 11 35 01          compressed raster
 *   1D 76 30 00 ...      GS v 0 header (width, height)
 *   [len16][0][LZO data] 4096-byte blocks
 *   1B 64 02             feed (roll)
 *   1F 11 11             status query
 *
 * Build:
 *   make cups
 */

#include <cups/raster.h>
#include <lzo/lzo1x.h>

#include <ctype.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#define BAND_SIZE 4096
#define MAX_PAGE_BYTES (64u * 1024u * 1024u)

static int debug_enabled(void) {
    static int cached = -1;
    if (cached < 0) {
        cached = getenv("A285M_CUPS_DEBUG") != NULL;
    }
    return cached;
}

/* Normalize an option key: lowercase, and drop '-' and '_'. CUPS may spell
 * a PPD option as "AutoCrop", "auto-crop", or "auto_crop". */
static void normalize_key(const char *key, size_t key_length,
                          char *out, size_t out_size) {
    size_t j = 0;
    for (size_t i = 0; i < key_length && j + 1 < out_size; i++) {
        unsigned char c = (unsigned char)key[i];
        if (c == '-' || c == '_') continue;
        out[j++] = (char)tolower(c);
    }
    out[j] = '\0';
}

static int keys_equal(const char *key, size_t key_length, const char *name) {
    char a[128];
    char b[128];
    normalize_key(key, key_length, a, sizeof(a));
    normalize_key(name, strlen(name), b, sizeof(b));
    return strcmp(a, b) == 0;
}

/* Boolean PPD options arrive as bare tokens: "AutoCrop" for true and
 * "noAutoCrop" for false. A name=value form is accepted too. */
static int flag_option(int argc, char *argv[], const char *name) {
    char normalized_name[128];
    normalize_key(name, strlen(name), normalized_name, sizeof(normalized_name));

    for (int i = 1; i < argc; i++) {
        const char *p = argv[i];
        while (*p) {
            while (*p == ' ') p++;
            if (!*p) break;

            const char *end = p;
            while (*end && *end != ' ') end++;
            const char *equals = memchr(p, '=', (size_t)(end - p));

            if (equals) {
                if (keys_equal(p, (size_t)(equals - p), name)) {
                    const char *value = equals + 1;
                    if (strncasecmp(value, "false", 5) == 0) return 0;
                    if (strncasecmp(value, "off", 3) == 0) return 0;
                    if (value[0] == '0') return 0;
                    return 1;
                }
            } else {
                char key[128];
                normalize_key(p, (size_t)(end - p), key, sizeof(key));
                size_t name_length = strlen(normalized_name);
                if (strcmp(key, normalized_name) == 0) return 1;
                if (strlen(key) == name_length + 2 &&
                    strncmp(key, "no", 2) == 0 &&
                    strcmp(key + 2, normalized_name) == 0) {
                    return 0;
                }
            }
            p = end;
        }
    }
    return -1;
}

/* Find a name=value option in the CUPS options argument(s). CUPS passes the
 * option list as one space-delimited argv element, but accept separate
 * elements too. */
static const char *find_option(int argc, char *argv[], const char *name) {
    for (int i = 1; i < argc; i++) {
        const char *p = argv[i];
        while (*p) {
            while (*p == ' ') p++;
            if (!*p) break;

            const char *end = p;
            while (*end && *end != ' ') end++;
            const char *equals = memchr(p, '=', (size_t)(end - p));
            if (equals && keys_equal(p, (size_t)(equals - p), name)) {
                return equals + 1;
            }
            p = end;
        }
    }
    return NULL;
}

static int density_level(int argc, char *argv[]) {
    const char *value = find_option(argc, argv, "Density");
    if (!value) return 0;

    if (strncasecmp(value, "light", 5) == 0) return 1;
    if (strncasecmp(value, "medium", 6) == 0) return 2;
    if (strncasecmp(value, "heavy", 5) == 0) return 3;
    if (strncasecmp(value, "strong", 6) == 0) return 3;
    if (strncasecmp(value, "veryheavy", 9) == 0) return 4;
    if (strncasecmp(value, "special", 7) == 0) return 13;
    if (strncasecmp(value, "default", 7) == 0) return 0;

    if (value[0] >= '0' && value[0] <= '9') {
        int level = atoi(value);
        if (level >= 0 && level <= 15) return level;
    }
    return 0;
}

static int bool_option(int argc, char *argv[], const char *name, int fallback) {
    int value = flag_option(argc, argv, name);
    return value >= 0 ? value : fallback;
}

/* Rendering=Photo dithers with Floyd-Steinberg; Rendering=Sharp (default)
 * thresholds at 50%. The older Dither=fs option is still accepted. */
static int dither_enabled(int argc, char *argv[]) {
    const char *rendering = find_option(argc, argv, "Rendering");
    if (rendering) return strncasecmp(rendering, "photo", 5) == 0;

    const char *value = find_option(argc, argv, "Dither");
    if (!value) return 0;
    if (strncasecmp(value, "fs", 2) == 0) return 1;
    if (strncasecmp(value, "floyd", 5) == 0) return 1;
    return 0;
}

static int sheet_mode(int argc, char *argv[]) {
    const char *value = find_option(argc, argv, "MediaType");
    if (!value) return 0;
    return strncasecmp(value, "sheet", 5) == 0;
}

static int write_bytes(FILE *out, const void *data, size_t length) {
    return fwrite(data, 1, length, out) == length ? 0 : -1;
}

static int put_density(FILE *out, int level) {
    int value;
    int heat = 100;

    switch (level) {
        case 1: value = 1; break;
        case 2: value = 2; break;
        case 3: value = 4; break;
        case 4: value = 4; heat = 150; break;
        case 13: value = 13; break;
        default: value = 0; break;
    }

    unsigned char density[] = {0x1F, 0x11, 0x02, (unsigned char)value};
    unsigned char heat_cmd[] = {0x1F, 0x11, 0x37, (unsigned char)heat};
    if (write_bytes(out, density, sizeof(density)) != 0) return -1;
    if (write_bytes(out, heat_cmd, sizeof(heat_cmd)) != 0) return -1;
    return 0;
}

static int put_job_header(FILE *out, int level) {
    unsigned char header[] = {
        0x1B, 0x40,             /* ESC @ */
        0x1F, 0x11, 0x8C, 0x04, /* model init (head is 203 DPI) */
        0x1F, 0x11, 0x0B        /* continuous media */
    };
    if (write_bytes(out, header, sizeof(header)) != 0) return -1;
    if (put_density(out, level) != 0) return -1;

    unsigned char compressed[] = {0x1F, 0x11, 0x35, 0x01};
    return write_bytes(out, compressed, sizeof(compressed));
}

static int put_gs_header(FILE *out, unsigned width_bytes, unsigned height) {
    unsigned char header[] = {
        0x1D, 0x76, 0x30, 0x00,
        (unsigned char)(width_bytes & 0xFF),
        (unsigned char)((width_bytes >> 8) & 0xFF),
        (unsigned char)(height & 0xFF),
        (unsigned char)((height >> 8) & 0xFF)
    };
    return write_bytes(out, header, sizeof(header));
}

static int put_lzo_block(FILE *out, const unsigned char *data, size_t length) {
    static unsigned char wrkmem[LZO1X_1_MEM_COMPRESS];
    unsigned char compressed[BAND_SIZE + BAND_SIZE / 16 + 64 + 3];
    lzo_uint compressed_length = sizeof(compressed);

    int rc = lzo1x_1_compress(data, length, compressed, &compressed_length, wrkmem);
    if (rc != LZO_E_OK || compressed_length > 0xFFFF) {
        fprintf(stderr, "A285M: LZO compression failed (rc=%d, len=%lu)\n",
                rc, (unsigned long)compressed_length);
        return -1;
    }

    unsigned char prefix[] = {
        (unsigned char)(compressed_length & 0xFF),
        (unsigned char)((compressed_length >> 8) & 0xFF),
        0
    };
    if (write_bytes(out, prefix, sizeof(prefix)) != 0) return -1;
    return write_bytes(out, compressed, compressed_length);
}

/* Convert one CUPS raster row to 8-bit luminance (0 = black, 255 = white). */
static void row_to_gray(unsigned char *dst, const unsigned char *src,
                        unsigned width, unsigned bpp, cups_cspace_t color_space) {
    if (bpp == 1) {
        /* CUPS 1-bit W is luminance (1 = white); K is ink (1 = black). */
        int invert = (color_space == CUPS_CSPACE_W);
        for (unsigned x = 0; x < width; x++) {
            int bit = (src[x / 8] & (0x80 >> (x % 8))) != 0;
            int black = invert ? !bit : bit;
            dst[x] = black ? 0 : 255;
        }
        return;
    }

    if (bpp == 8) {
        memcpy(dst, src, width);
        return;
    }

    if (bpp == 16) {
        for (unsigned x = 0; x < width; x++) {
            unsigned value = ((unsigned)src[x * 2] << 8) | src[x * 2 + 1];
            dst[x] = (unsigned char)(value >> 8);
        }
        return;
    }

    if (bpp == 24) {
        for (unsigned x = 0; x < width; x++) {
            unsigned r = src[x * 3 + 0];
            unsigned g = src[x * 3 + 1];
            unsigned b = src[x * 3 + 2];
            dst[x] = (unsigned char)((r * 299 + g * 587 + b * 114) / 1000);
        }
        return;
    }

    if (bpp == 32) {
        if (color_space == CUPS_CSPACE_CMYK || color_space == CUPS_CSPACE_KCMY) {
            unsigned k = (color_space == CUPS_CSPACE_KCMY) ? 0 : 3;
            for (unsigned x = 0; x < width; x++) {
                unsigned ink = src[x * 4 + k];
                dst[x] = (unsigned char)(255 - ink);
            }
            return;
        }

        for (unsigned x = 0; x < width; x++) {
            unsigned r = src[x * 4 + 0];
            unsigned g = src[x * 4 + 1];
            unsigned b = src[x * 4 + 2];
            dst[x] = (unsigned char)((r * 299 + g * 587 + b * 114) / 1000);
        }
        return;
    }

    memset(dst, 255, width);
}

/* Pack luminance to 1-bit, optionally with Floyd-Steinberg error diffusion. */
static int pack_gray(const unsigned char *gray, unsigned width, unsigned height,
                     unsigned char *packed, unsigned bytes_per_line, int dither) {
    int *work = NULL;

    if (dither) {
        size_t pixels = (size_t)width * height;
        work = malloc(pixels * sizeof(int));
        if (!work) {
            fprintf(stderr, "A285M: out of memory for dithering\n");
            return -1;
        }
        for (size_t i = 0; i < pixels; i++) work[i] = gray[i];
    }

    for (unsigned y = 0; y < height; y++) {
        for (unsigned x = 0; x < width; x++) {
            size_t index = (size_t)y * width + x;
            int value;

            if (work) {
                value = work[index];
                int output = value < 128 ? 0 : 255;
                int error = value - output;
                work[index] = output;

                if (x + 1 < width) work[index + 1] += error * 7 / 16;
                if (y + 1 < height) {
                    if (x > 0) work[index + width - 1] += error * 3 / 16;
                    work[index + width] += error * 5 / 16;
                    if (x + 1 < width) work[index + width + 1] += error / 16;
                }
                value = output;
            } else {
                value = gray[index];
            }

            if (value < 128) {
                packed[(size_t)y * bytes_per_line + x / 8] |=
                    (unsigned char)(0x80 >> (x % 8));
            }
        }
    }

    free(work);
    return 0;
}

/* Find the first and last rows that contain printed pixels. Leading and
 * trailing white space is not sent to the printer. On a roll this makes a
 * short receipt use only the paper it needs instead of feeding a full A4
 * page, and removes the margins CUPS adds when it centers a fit-to-page
 * document. */
static unsigned first_content_row(const unsigned char *packed, unsigned height,
                                  unsigned bytes_per_line) {
    for (unsigned y = 0; y < height; y++) {
        const unsigned char *row = packed + (size_t)y * bytes_per_line;
        for (unsigned i = 0; i < bytes_per_line; i++) {
            if (row[i] != 0) return y;
        }
    }
    return height;
}

static unsigned last_content_row(const unsigned char *packed, unsigned height,
                                 unsigned bytes_per_line) {
    for (unsigned y = height; y > 0; y--) {
        const unsigned char *row = packed + (size_t)(y - 1) * bytes_per_line;
        for (unsigned i = 0; i < bytes_per_line; i++) {
            if (row[i] != 0) return y;
        }
    }
    return 0;
}

int main(int argc, char *argv[]) {
    signal(SIGPIPE, SIG_IGN);
    if (lzo_init() != LZO_E_OK) {
        fprintf(stderr, "A285M: lzo_init failed\n");
        return 1;
    }

    int level = density_level(argc, argv);
    int crop = bool_option(argc, argv, "AutoCrop", 1);
    int dither = dither_enabled(argc, argv);
    int sheets = sheet_mode(argc, argv);

    cups_raster_t *raster = cupsRasterOpen(fileno(stdin), CUPS_RASTER_READ);
    if (!raster) {
        fprintf(stderr, "A285M: cannot open CUPS raster stream\n");
        return 1;
    }

    cups_page_header2_t header;
    unsigned page_number = 0;
    int header_sent = 0;
    int status = 0;

    while (cupsRasterReadHeader2(raster, &header)) {
        page_number++;

        if (header.cupsColorOrder != CUPS_ORDER_CHUNKED && header.cupsBitsPerPixel != 1) {
            fprintf(stderr,
                    "A285M: unsupported raster layout on page %u "
                    "(color order %d, bpp %u)\n",
                    page_number, header.cupsColorOrder, header.cupsBitsPerPixel);
            status = 1;
            break;
        }

        unsigned width = header.cupsWidth;
        unsigned height = header.cupsHeight;
        unsigned bpp = header.cupsBitsPerPixel;
        unsigned bytes_per_line = (width + 7) / 8;
        size_t page_bytes = (size_t)bytes_per_line * height;
        unsigned row_bytes = header.cupsBytesPerLine;

        if (width == 0 || height == 0) {
            fprintf(stderr, "A285M: skipping empty page %u\n", page_number);
            continue;
        }
        if (page_bytes == 0 || page_bytes > MAX_PAGE_BYTES) {
            fprintf(stderr, "A285M: page %u is too large (%lu bytes)\n",
                    page_number, (unsigned long)page_bytes);
            status = 1;
            break;
        }
        if (row_bytes < (width * bpp + 7) / 8) {
            row_bytes = (width * bpp + 7) / 8;
        }

        unsigned char *row = malloc(row_bytes);
        unsigned char *gray = malloc((size_t)width * height);
        unsigned char *packed = calloc(page_bytes, 1);
        if (!row || !gray || !packed) {
            fprintf(stderr, "A285M: out of memory on page %u\n", page_number);
            free(row);
            free(gray);
            free(packed);
            status = 1;
            break;
        }

        int read_ok = 1;
        for (unsigned y = 0; y < height; y++) {
            if (!cupsRasterReadPixels(raster, row, header.cupsBytesPerLine)) {
                fprintf(stderr, "A285M: short raster data on page %u at row %u\n",
                        page_number, y);
                read_ok = 0;
                break;
            }
            row_to_gray(gray + (size_t)y * width, row, width, bpp,
                        header.cupsColorSpace);
        }
        free(row);

        if (!read_ok) {
            free(gray);
            free(packed);
            status = 1;
            break;
        }

        if (debug_enabled()) {
            unsigned minimum = 255;
            unsigned maximum = 0;
            for (unsigned x = 0; x < width; x++) {
                if (gray[x] < minimum) minimum = gray[x];
                if (gray[x] > maximum) maximum = gray[x];
            }
            fprintf(stderr,
                    "A285M: page %u %ux%u bpl=%u bpp=%u cspace=%d order=%d "
                    "row0 min=%u max=%u first=%02x %02x %02x %02x\n",
                    page_number, width, height, bytes_per_line, bpp,
                    header.cupsColorSpace, header.cupsColorOrder,
                    minimum, maximum,
                    width > 0 ? gray[0] : 0,
                    width > 1 ? gray[1] : 0,
                    width > 2 ? gray[2] : 0,
                    width > 3 ? gray[3] : 0);
        }

        if (pack_gray(gray, width, height, packed, bytes_per_line, dither) != 0) {
            free(gray);
            free(packed);
            status = 1;
            break;
        }
        free(gray);

        unsigned start_row = 0;
        unsigned printable_height = height;
        if (crop && !sheets) {
            unsigned first = first_content_row(packed, height, bytes_per_line);
            unsigned last = last_content_row(packed, height, bytes_per_line);
            if (first >= height || last == 0) {
                fprintf(stderr, "A285M: page %u is blank; skipping\n", page_number);
                free(packed);
                continue;
            }
            /* Keep a small top margin (2 mm) so the first printed row is not
             * right at the tear edge. */
            const unsigned top_margin = 16; /* 2 mm at 8 dots/mm */
            start_row = first > top_margin ? first - top_margin : 0;
            printable_height = last - start_row;
        }

        if (printable_height == 0) {
            fprintf(stderr, "A285M: page %u has no printable rows; skipping\n", page_number);
            free(packed);
            continue;
        }

        if (!header_sent) {
            if (put_job_header(stdout, level) != 0) {
                free(packed);
                status = 1;
                break;
            }
            header_sent = 1;
        }

        if (put_gs_header(stdout, bytes_per_line, printable_height) != 0) {
            free(packed);
            status = 1;
            break;
        }

        const unsigned char *printable = packed + (size_t)start_row * bytes_per_line;
        size_t printable_bytes = (size_t)bytes_per_line * printable_height;
        for (size_t offset = 0; offset < printable_bytes; offset += BAND_SIZE) {
            size_t chunk = printable_bytes - offset;
            if (chunk > BAND_SIZE) chunk = BAND_SIZE;
            if (put_lzo_block(stdout, printable + offset, chunk) != 0) {
                status = 1;
                break;
            }
        }
        free(packed);

        if (status != 0) break;

        if (!sheets) {
            unsigned char feed[] = {0x1B, 0x64, 0x02};
            if (write_bytes(stdout, feed, sizeof(feed)) != 0) {
                status = 1;
                break;
            }
        }

        fprintf(stderr, "A285M: queued page %u (%ux%u dots, crop row %u)\n",
                page_number, width, printable_height, start_row);
    }

    cupsRasterClose(raster);

    /* A completely blank document still needs a motor-stop event, otherwise
     * the daemon would wait until its print timeout. Feed a couple of lines
     * to start and stop the mechanism. */
    if (!header_sent) {
        put_job_header(stdout, level);
        unsigned char blank_feed[] = {0x1B, 0x64, 0x02};
        if (write_bytes(stdout, blank_feed, sizeof(blank_feed)) != 0) status = 1;
    }

    /* The backend/daemon use this final query to confirm complete spool data
     * and to wait for the printer's motor-stop event. Always send it. */
    unsigned char query[] = {0x1F, 0x11, 0x11};
    if (write_bytes(stdout, query, sizeof(query)) != 0) status = 1;
    if (fflush(stdout) != 0) status = 1;

    return status;
}
