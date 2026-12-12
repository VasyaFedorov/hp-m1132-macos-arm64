/*
 * rastertozjs.c — CUPS raster filter for ZjStream printers
 *
 * Converts CUPS raster input to Zenographics ZjStream format with JBIG
 * compression, using the HP M1132 wire format (Model 4).
 *
 * Pipeline: PDF → cgpdftoraster (macOS built-in) → rastertozjs → printer
 *
 * Based on foo2zjs from the foo2zjs project by Rick Richardson.
 * Rewritten as a native CUPS raster filter.
 *
 * Derived from faradayfury/printer-all and Diego-Rebello/hp-m1132-arm64.
 * Modified for LaserJet M1132 USB on 2026-12-12.
 * License: GPL v2 or later (same as foo2zjs)
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdint.h>
#include <signal.h>
#include <cups/cups.h>
#include <cups/raster.h>
#include <cups/ppd.h>
#include "jbig.h"
#include "zjs.h"

/* hp-m1132-arm64: the ppd* API is deprecated in libcups but still the only
 * way for a raster filter to see the queue's PPD defaults. */
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

/* ---------- ZJS output helpers ---------- */

static void
chunk_write_rsvd(unsigned long type, unsigned int rsvd,
                 unsigned long items, unsigned long size, FILE *fp)
{
    ZJ_HEADER chunk;
    chunk.type = be32(type);
    chunk.items = be32(items);
    chunk.size = be32(sizeof(ZJ_HEADER) + size);
    chunk.reserved = be16(rsvd);
    chunk.signature = 0x5a5a;
    if (fwrite(&chunk, 1, sizeof(chunk), fp) != sizeof(chunk))
    {
        fprintf(stderr, "ERROR: rastertozjs: chunk_write failed\n");
        exit(1);
    }
}

static void
chunk_write(unsigned long type, unsigned long items, unsigned long size,
            FILE *fp)
{
    chunk_write_rsvd(type, 0, items, size, fp);
}

static void
item_uint32_write(unsigned short item, unsigned long value, FILE *fp)
{
    ZJ_ITEM_UINT32 rec;
    rec.header.size = be32(sizeof(ZJ_ITEM_UINT32));
    rec.header.item = be16(item);
    rec.header.type = ZJIT_UINT32;
    rec.header.param = 0;
    rec.value = be32(value);
    if (fwrite(&rec, 1, sizeof(rec), fp) != sizeof(rec))
    {
        fprintf(stderr, "ERROR: rastertozjs: item_uint32_write failed\n");
        exit(1);
    }
}

/* ---------- JBIG compressed data chain ---------- */

typedef struct _BIE_CHAIN {
    unsigned char   *data;
    size_t          len;
    struct _BIE_CHAIN *next;
} BIE_CHAIN;

static void
free_chain(BIE_CHAIN *chain)
{
    BIE_CHAIN *next;
    next = chain;
    while ((chain = next))
    {
        next = chain->next;
        if (chain->data)
            free(chain->data);
        free(chain);
    }
}

static long JbgOptions[5] = {
    JBG_ILEAVE | JBG_SMID,
    JBG_DELAY_AT | JBG_LRLTWO | JBG_TPDON | JBG_TPBON | JBG_DPON,
    128,
    16,
    0
};

static void
output_jbig(unsigned char *start, size_t len, void *cbarg)
{
    BIE_CHAIN *current, **root = (BIE_CHAIN **)cbarg;

    if (*root == NULL)
    {
        *root = malloc(sizeof(BIE_CHAIN));
        if (!*root)
        {
            fprintf(stderr, "ERROR: rastertozjs: malloc failed\n");
            exit(1);
        }
        (*root)->data = NULL;
        (*root)->next = NULL;
        (*root)->len = 0;
    }

    current = *root;
    while (current->next)
        current = current->next;

    while (len > 0)
    {
        size_t size = current == *root ? 20 : 65536;
        size_t amt, left;

        if (!current->data)
        {
            current->data = malloc(size);
            if (!current->data)
            {
                fprintf(stderr, "ERROR: rastertozjs: malloc failed\n");
                exit(1);
            }
        }

        left = size - current->len;
        amt = len > left ? left : len;
        memcpy(current->data + current->len, start, amt);
        current->len += amt;
        len -= amt;
        start += amt;

        if (current->len == size)
        {
            current->next = malloc(sizeof(BIE_CHAIN));
            if (!current->next)
            {
                fprintf(stderr, "ERROR: rastertozjs: malloc failed\n");
                exit(1);
            }
            current = current->next;
            current->data = NULL;
            current->next = NULL;
            current->len = 0;
        }
    }
}

/* ---------- ZJS page/plane output ---------- */

#define PADTO   4
#define EXTRA_PAD 16

/* A usable chain starts with the 20-byte BIH and has at least one BID */
static int
chain_valid(const BIE_CHAIN *root)
{
    return root && root->next && root->len == 20;
}

static void
write_jbig(FILE *fp, const BIE_CHAIN *chain)
{
    const BIE_CHAIN *current;

    chunk_write(ZJT_JBIG_BIH, 0, chain->len, fp);
    fwrite(chain->data, 1, chain->len, fp);
    for (current = chain->next; current && current->len; current = current->next)
    {
        size_t len = current->len;
        size_t pad_len = 0;
        static const unsigned char padding[EXTRA_PAD + PADTO - 1] = {0};

        if (!current->next || !current->next->len)
            pad_len = EXTRA_PAD + (PADTO - len % PADTO) % PADTO;
        chunk_write(ZJT_JBIG_BID, 0, len + pad_len, fp);
        fwrite(current->data, 1, len, fp);
        fwrite(padding, 1, pad_len, fp);
    }
    chunk_write(ZJT_END_JBIG, 0, 0, fp);
}

static void
start_doc(FILE *fp, int density, const char *title)
{
    char name[64];
    size_t n = 0;

    /* PJL is line-oriented. Never put control characters in the job name. */
    for (; *title && n < sizeof(name) - 1; title++)
        if (*title >= 0x20 && *title < 0x7f && *title != '"')
            name[n++] = *title;
    name[n] = '\0';

    fprintf(fp, "\033%%-12345X@PJL USTATUS JOB=ON\r\n");
    fprintf(fp, "@PJL USTATUS PAGE=ON\r\n");
    fprintf(fp, "@PJL USTATUS DEVICE=ON\r\n");
    fprintf(fp, "@PJL INFO STATUS\r\n");
    if (n)
        fprintf(fp, "@PJL JOB NAME=%s\r\n", name);
    else
        fprintf(fp, "@PJL JOB\r\n");
    fprintf(fp, "@PJL SET DENSITY = %d\r\n", density);
    fprintf(fp, "@PJL SET JAMRECOVERY = OFF\r\n");
    fprintf(fp, "@PJL ENTER LANGUAGE=ZJS\r\n");
    fwrite("JZJZ", 1, 4, fp);

    chunk_write_rsvd(ZJT_START_DOC, 12, 1, sizeof(ZJ_ITEM_UINT32), fp);
    item_uint32_write(ZJI_DMCOLLATE, 0, fp);
}

static void
end_doc(FILE *fp)
{
    chunk_write(ZJT_END_DOC, 0, 0, fp);
    fprintf(fp, "\033%%-12345X@PJL EOJ\r\n");
    fprintf(fp, "\033%%-12345X");
}

typedef struct {
    unsigned int width;
    unsigned int height;
    int paper_code;
    int media_code;
    int source_code;
    int copies;
    int blank;
    off_t begin;
    off_t end;
} PrintPage;

static void
start_page(FILE *fp, const PrintPage *page, int economode, int first_back)
{
    /* Keep item order, reserved byte count and geometry of the M1132 format. */
    const int nitems = 13;
    chunk_write_rsvd(ZJT_START_PAGE, nitems * 12, nitems,
                     nitems * sizeof(ZJ_ITEM_UINT32), fp);
    item_uint32_write(ZJI_DMPAPER, page->paper_code, fp);
    item_uint32_write(ZJI_DMCOPIES, page->copies, fp);
    item_uint32_write(ZJI_DMDEFAULTSOURCE, page->source_code, fp);
    item_uint32_write(ZJI_DMMEDIATYPE, first_back ? DMMEDIA_LETTERHEAD : page->media_code, fp);
    item_uint32_write(ZJI_NBIE, 1, fp);
    item_uint32_write(ZJI_RESOLUTION_X, 600, fp);
    item_uint32_write(ZJI_RESOLUTION_Y, 600, fp);
    item_uint32_write(ZJI_RASTER_X, page->width, fp);
    item_uint32_write(ZJI_RASTER_Y, page->height, fp);
    item_uint32_write(ZJI_VIDEO_BPP, 1, fp);
    item_uint32_write(ZJI_VIDEO_X, page->width, fp);
    item_uint32_write(ZJI_VIDEO_Y, page->height, fp);
    item_uint32_write(ZJI_ECONOMODE, economode, fp);
}

/* ---------- Mapping functions ---------- */

static int
map_paper_code(const char *name)
{
    if (!name || !name[0])
        return 0;

    if (strcmp(name, "Letter") == 0)       return DMPAPER_LETTER;
    if (strcmp(name, "Legal") == 0)        return DMPAPER_LEGAL;
    if (strcmp(name, "Executive") == 0)    return DMPAPER_EXECUTIVE;
    if (strcmp(name, "A4") == 0)           return DMPAPER_A4;
    if (strcmp(name, "A5") == 0)           return DMPAPER_A5;
    if (strcmp(name, "A6") == 0)           return 70;
    if (strcmp(name, "B5") == 0)           return DMPAPER_B5;
    if (strcmp(name, "Env10") == 0)        return DMPAPER_ENV_10;
    if (strcmp(name, "EnvDL") == 0)        return DMPAPER_ENV_DL;
    if (strcmp(name, "EnvC5") == 0)        return DMPAPER_ENV_C5;
    if (strcmp(name, "EnvISOB5") == 0)        return DMPAPER_ENV_B5;
    if (strcmp(name, "EnvMonarch") == 0)   return DMPAPER_ENV_MONARCH;
    if (strcmp(name, "Postcard") == 0)     return DMPAPER_JAPANESE_POSTCARD;
    return 0;
}

static int
map_media_code(unsigned int code)
{
    /* HP's codes from the PPD. An unset cupsMediaType means Plain. */
    switch (code)
    {
    case 1: case 2: case 258: case 262: case 263: case 265: case 267:
    case 282: case 283: case 513: case 516:
        return (int)code;
    default:
        return DMMEDIA_STANDARD;
    }
}

static int
map_source_code(unsigned media_position)
{
    switch (media_position)
    {
    case 1:  return DMBIN_UPPER;
    case 2:  return DMBIN_LOWER;
    case 4:  return DMBIN_MANUAL;
    default: return DMBIN_AUTO;
    }
}

/* ---------- CUPS options parsing ---------- */

static int
is_true(const char *val)
{
    return val && (!strcasecmp(val, "true") || !strcasecmp(val, "on") ||
                   !strcasecmp(val, "yes") || !strcmp(val, "1"));
}

static void
set_density(const char *val, int *density)
{
    if (val && val[0] >= '1' && val[0] <= '5' && val[1] == '\0')
        *density = val[0] - '0';
}

typedef enum { SIMPLEX, DUPLEX_LONG, DUPLEX_SHORT } DuplexMode;

static DuplexMode
parse_duplex(const char *choice)
{
    if (choice && (!strcasecmp(choice, "DuplexNoTumble") || !strcasecmp(choice, "two-sided-long-edge")))
        return DUPLEX_LONG;
    if (choice && (!strcasecmp(choice, "DuplexTumble") || !strcasecmp(choice, "two-sided-short-edge")))
        return DUPLEX_SHORT;
    return SIMPLEX;
}

/* hp-m1132-arm64: start from the PPD defaults (CUPS only puts explicitly
 * set job options in argv[5]), then apply the job options on top. */
static void
parse_options(const char *options, int *density, int *economode, int *collate,
              DuplexMode *duplex, int *duplex_explicit)
{
    cups_option_t *opts = NULL;
    int num_opts;
    const char *val;
    ppd_file_t *ppd;
    ppd_choice_t *choice;

    num_opts = cupsParseOptions(options ? options : "", 0, &opts);

    if ((val = getenv("PPD")) != NULL && (ppd = ppdOpenFile(val)) != NULL)
    {
        ppdMarkDefaults(ppd);
        cupsMarkOptions(ppd, num_opts, opts);

        if ((choice = ppdFindMarkedChoice(ppd, "Density")) != NULL)
            set_density(choice->choice, density);
        if ((choice = ppdFindMarkedChoice(ppd, "EconoMode")) != NULL)
            *economode = is_true(choice->choice);
        if ((choice = ppdFindMarkedChoice(ppd, "Collate")) != NULL)
            *collate = is_true(choice->choice);
        if ((choice = ppdFindMarkedChoice(ppd, "Duplex")) != NULL)
            *duplex = parse_duplex(choice->choice);

        ppdClose(ppd);
    }

    /* Job options, also used directly when running without a PPD */
    set_density(cupsGetOption("Density", num_opts, opts), density);

    if ((val = cupsGetOption("EconoMode", num_opts, opts)) != NULL)
        *economode = is_true(val);

    val = cupsGetOption("Quality", num_opts, opts);
    if (val && strcasecmp(val, "draft") == 0)
        *economode = 1;
    val = cupsGetOption("print-quality", num_opts, opts);
    if (val && strcmp(val, "3") == 0)
        *economode = 1;

    if ((val = cupsGetOption("Collate", num_opts, opts)) != NULL)
        *collate = is_true(val);
    if ((val = cupsGetOption("multiple-document-handling", num_opts, opts)) != NULL)
        *collate = strcmp(val, "separate-documents-uncollated-copies") != 0;

    val = cupsGetOption("Duplex", num_opts, opts);
    if (!val)
        val = cupsGetOption("sides", num_opts, opts);
    if (val)
    {
        *duplex = parse_duplex(val);
        *duplex_explicit = 1;
    }

    cupsFreeOptions(num_opts, opts);
}

/* ---------- Signal handling ---------- */

static volatile sig_atomic_t Canceled = 0;

static void
cancel_handler(int sig)
{
    (void)sig;
    Canceled = 1;
}

/* At 600 dpi, Legal is the largest supported sheet (5100 by 8400 before margins). */
static int
valid_header(const cups_page_header2_t *header)
{
    return header->HWResolution[0] == 600 && header->HWResolution[1] == 600 &&
           header->cupsWidth > 0 && header->cupsWidth <= 5100 &&
           header->cupsHeight > 0 && header->cupsHeight <= 8400 &&
           header->cupsBitsPerPixel == 1 && header->cupsBitsPerColor == 1 &&
           header->cupsColorOrder == CUPS_ORDER_CHUNKED &&
           (header->cupsColorSpace == CUPS_CSPACE_W || header->cupsColorSpace == CUPS_CSPACE_K) &&
           header->cupsBytesPerLine == (header->cupsWidth + 7) / 8 &&
           header->NumCopies <= 999;
}

static int
encode_page(cups_raster_t *ras, const cups_page_header2_t *header, int rotate,
            BIE_CHAIN **chain, int *blank)
{
    unsigned int jbig_width = (header->cupsWidth + 127) & ~127U;
    unsigned int padded_row_size = jbig_width / 8;
    unsigned int row_size = header->cupsBytesPerLine;
    unsigned int final_bits = header->cupsWidth % 8;
    unsigned char *bitmap = calloc(header->cupsHeight, padded_row_size);
    struct jbg_enc_state encoder;
    unsigned int y;

    if (!bitmap)
        return 0;
    for (y = 0; ras && y < header->cupsHeight && !Canceled; y++)
    {
        unsigned char input_row[638]; /* ceil(5100 / 8) at the largest sheet width */
        unsigned int line = rotate ? header->cupsHeight - 1 - y : y;
        unsigned char *row = bitmap + (size_t)line * padded_row_size;
        unsigned char *input = rotate ? input_row : row;
        if (cupsRasterReadPixels(ras, input, row_size) != row_size)
            break;
        if (header->cupsColorSpace == CUPS_CSPACE_W)
            for (unsigned int x = 0; x < row_size; x++)
                input[x] ^= 0xFF;
        if (rotate)
        {
            /* Reverse actual pixels, excluding CUPS/JBIG padding at the right. */
            for (unsigned int x = 0; x < header->cupsWidth; x++)
            {
                unsigned int target = header->cupsWidth - 1 - x;
                if (input[x / 8] & (0x80U >> (x % 8)))
                    row[target / 8] |= 0x80U >> (target % 8);
            }
        }
        else if (final_bits)
            row[row_size - 1] &= 0xffU << (8 - final_bits);
    }
    if ((ras && y != header->cupsHeight) || Canceled)
    {
        free(bitmap);
        return 0;
    }
    if (blank)
    {
        unsigned char ink = 0;
        for (size_t i = 0; i < (size_t)header->cupsHeight * padded_row_size; i++)
            ink |= bitmap[i];
        *blank = !ink;
    }
    jbg_enc_init(&encoder, jbig_width, header->cupsHeight, 1, &bitmap, output_jbig, chain);
    jbg_enc_options(&encoder, JbgOptions[0], JbgOptions[1], JbgOptions[2], JbgOptions[3], JbgOptions[4]);
    jbg_enc_out(&encoder);
    jbg_enc_free(&encoder);
    free(bitmap);
    return chain_valid(*chain);
}

static FILE *
open_copy_spool(void)
{
    char path[1024];
    int fd = cupsTempFd(path, sizeof(path));
    if (fd < 0)
        return NULL;
    if (unlink(path) != 0)
    {
        close(fd);
        return NULL;
    }
    FILE *stream = fdopen(fd, "w+b");
    if (!stream)
        close(fd);
    return stream;
}

typedef struct {
    FILE *stream;
    PrintPage *pages;
    size_t count;
    size_t capacity;
} PrintSpool;

static int
spool_page(PrintSpool *spool, PrintPage page, const BIE_CHAIN *chain)
{
    if (spool->count == spool->capacity)
    {
        size_t capacity = spool->capacity ? 2 * spool->capacity : 16;
        if (capacity <= spool->capacity || capacity > SIZE_MAX / sizeof(page))
            return 0;
        PrintPage *pages = realloc(spool->pages, capacity * sizeof(page));
        if (!pages)
            return 0;
        spool->pages = pages;
        spool->capacity = capacity;
    }
    page.begin = ftello(spool->stream);
    write_jbig(spool->stream, chain);
    page.end = ftello(spool->stream);
    if (ferror(spool->stream) || page.begin < 0 || page.end <= page.begin)
        return 0;
    spool->pages[spool->count++] = page;
    return 1;
}

static int
print_spooled_page(FILE *spool, const PrintPage *page, int economode, int first_back)
{
    char buffer[65536];
    if (Canceled || fseeko(spool, page->begin, SEEK_SET) != 0)
        return 0;
    if (first_back)
        chunk_write(ZJT_2600N_PAUSE, 0, 0, stdout);
    start_page(stdout, page, economode, first_back);
    for (off_t remaining = page->end - page->begin; remaining > 0 && !Canceled; )
    {
        size_t length = remaining > (off_t)sizeof(buffer) ? sizeof(buffer) : (size_t)remaining;
        if (fread(buffer, 1, length, spool) != length || fwrite(buffer, 1, length, stdout) != length)
            return 0;
        remaining -= length;
    }
    if (Canceled)
        return 0;
    chunk_write(ZJT_END_PAGE, 0, 0, stdout);
    return !ferror(stdout);
}

static int
print_spooled_document(const PrintSpool *spool, DuplexMode duplex, int copies, int economode)
{
    size_t step = duplex == SIMPLEX ? 1 : 2;
    for (int copy = 0; copy < copies; copy++)
    {
        for (size_t front = 0; front < spool->count; front += step)
            if (!print_spooled_page(spool->stream, &spool->pages[front], economode, 0))
                return 0;
        /* The M1132 stacks fronts face down. Feed the backs from the end. */
        /* Core Graphics may append a blank back to a one-page job. */
        if (duplex != SIMPLEX && !(spool->count == 2 && spool->pages[1].blank))
            for (size_t back = spool->count; back > 1; back -= 2)
                if (!print_spooled_page(spool->stream, &spool->pages[back - 1], economode,
                                        back == spool->count))
                    return 0;
    }
    return 1;
}

int
main(int argc, char *argv[])
{
    int density = 3;
    int economode = 0;
    int collate = 1;
    int failed = 0;
    int started = 0;
    int page = 0;
    int doc_copies = 1;
    int copies = 1;
    int last_paper = 0;
    int last_media = 0;
    PrintSpool spool = {0};
    PrintPage output_page;
    cups_page_header2_t last_header;
    DuplexMode duplex = SIMPLEX;
    int duplex_explicit = 0;
    cups_page_header2_t header;

    if (argc < 6 || argc > 7)
    {
        fprintf(stderr, "Usage: %s job user title copies options [file]\n", argv[0]);
        return 1;
    }
    char *end;
    errno = 0;
    long job_copies = strtol(argv[4], &end, 10);
    if (errno || *end || job_copies < 1 || job_copies > 999)
    {
        fprintf(stderr, "ERROR: rastertozjs: expected 1 to 999 copies\n");
        return 1;
    }
    signal(SIGTERM, cancel_handler);
    signal(SIGPIPE, SIG_IGN);
    parse_options(argv[5], &density, &economode, &collate, &duplex, &duplex_explicit);

    int fd = argc == 7 ? open(argv[6], O_RDONLY | O_CLOEXEC) : STDIN_FILENO;
    if (fd < 0)
    {
        fprintf(stderr, "ERROR: rastertozjs: cannot open input: %s\n", strerror(errno));
        return 1;
    }
    cups_raster_t *ras = cupsRasterOpen(fd, CUPS_RASTER_READ);
    if (!ras)
    {
        fprintf(stderr, "ERROR: rastertozjs: cannot open CUPS raster\n");
        if (argc == 7)
            close(fd);
        return 1;
    }

    while (!Canceled && cupsRasterReadHeader2(ras, &header))
    {
        page++;
        if (page == 1 && !duplex_explicit && header.Duplex)
            duplex = header.Tumble ? DUPLEX_SHORT : DUPLEX_LONG;
        if (!valid_header(&header))
        {
            fprintf(stderr, "ERROR: rastertozjs: unsupported raster geometry or format on page %d\n", page);
            failed = 1;
            break;
        }
        header.cupsPageSizeName[sizeof(header.cupsPageSizeName) - 1] = '\0';
        int paper_code = map_paper_code(header.cupsPageSizeName);
        if (!paper_code)
        {
            fprintf(stderr, "ERROR: rastertozjs: unsupported paper size on page %d\n", page);
            failed = 1;
            break;
        }
        /* CUPS can provide copies in the header or argv[4]. Never multiply them. */
        copies = header.NumCopies > 1 ? (int)header.NumCopies : (int)job_copies;
        if (page == 1 && (duplex != SIMPLEX || (collate && copies > 1)))
        {
            doc_copies = collate ? copies : 1;
            spool.stream = open_copy_spool();
            if (!spool.stream)
            {
                fprintf(stderr, "ERROR: rastertozjs: cannot open print spool\n");
                failed = 1;
                break;
            }
        }
        int media = map_media_code(header.cupsMediaType);
        if (duplex != SIMPLEX && page > 1 && (paper_code != last_paper || media != last_media))
        {
            fprintf(stderr, "ERROR: rastertozjs: manual duplex needs the same paper on every page\n");
            failed = 1;
            break;
        }
        last_paper = paper_code;
        last_media = media;
        last_header = header;

        BIE_CHAIN *chain = NULL;
        int blank = 0;
        /* cupsBackSide=Normal gives us unrotated backs. On the M1132 a long-edge
         * flip needs 180 degrees when the stack goes back printed side down,
         * with its original bottom edge first. */
        if (!encode_page(ras, &header, duplex == DUPLEX_LONG && page % 2 == 0, &chain,
                         duplex != SIMPLEX && page == 2 ? &blank : NULL))
        {
            free_chain(chain);
            fprintf(stderr, "ERROR: rastertozjs: cannot read or encode page %d\n", page);
            failed = 1;
            break;
        }
        output_page = (PrintPage){
            .width = header.cupsWidth, .height = header.cupsHeight,
            .paper_code = paper_code, .media_code = media,
            .source_code = map_source_code(header.MediaPosition),
            .copies = spool.stream && collate ? 1 : copies,
            .blank = blank
        };
        if (spool.stream)
            failed = !spool_page(&spool, output_page, chain);
        else
        {
            if (!started)
            {
                start_doc(stdout, density, argv[3]);
                started = 1;
            }
            start_page(stdout, &output_page, economode, 0);
            write_jbig(stdout, chain);
            chunk_write(ZJT_END_PAGE, 0, 0, stdout);
            failed = ferror(stdout);
            if (!failed)
                fprintf(stderr, "PAGE: %d %d\n", page, copies);
        }
        free_chain(chain);
        if (failed)
            break;
    }
    if (!page && !Canceled)
    {
        fprintf(stderr, "ERROR: rastertozjs: no pages in CUPS raster\n");
        failed = 1;
    }
    if (spool.stream && !failed && !Canceled)
    {
        if (duplex != SIMPLEX && page > 1 && page % 2)
        {
            BIE_CHAIN *blank = NULL;
            failed = !encode_page(NULL, &last_header, 0, &blank, NULL) || !spool_page(&spool, output_page, blank);
            free_chain(blank);
        }
        if (fflush(spool.stream) == EOF)
            failed = 1;
        if (!failed && !Canceled)
        {
            start_doc(stdout, density, argv[3]);
            started = 1;
            failed = !print_spooled_document(&spool, duplex, doc_copies, economode);
            if (!failed)
                for (int printed = 1; printed <= page; printed++)
                    fprintf(stderr, "PAGE: %d %d\n", printed, collate ? doc_copies : copies);
        }
    }
    if (spool.stream)
        fclose(spool.stream);
    free(spool.pages);
    if (started)
        end_doc(stdout);
    if (fflush(stdout) == EOF || ferror(stdout))
        failed = 1;
    if (failed)
        fprintf(stderr, "ERROR: rastertozjs: print conversion failed\n");

    cupsRasterClose(ras);
    if (argc == 7)
        close(fd);
    return Canceled || failed ? 1 : 0;
}
