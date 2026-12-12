#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Exercise the local macOS PDF -> Raster -> ZjStream pipeline without a queue."""

from dataclasses import dataclass
from pathlib import Path
import hashlib
import os
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory


@dataclass
class Page:
    items: dict
    jbig: bytes


def run(args, **kwargs):
    result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **kwargs)
    if result.returncode:
        raise RuntimeError(f"{args} failed: {result.stderr.decode(errors='replace')}")
    return result.stdout


def sample_pdf(path, page_count, landscape=False):
    """Use a different asymmetric shape on each page so order and rotation are visible."""
    width, height = (841.89, 595.28) if landscape else (595.28, 841.89)
    pages = " ".join(f"{number} 0 R" for number in range(3, 3 + 2 * page_count, 2))
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>",
               f"<< /Type /Pages /Count {page_count} /Kids [{pages}] >>".encode()]
    for number in range(page_count):
        content_id = len(objects) + 2
        objects.append((f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {width} {height}]"
                        f" /Resources << >> /Contents {content_id} 0 R >>").encode())
        shape = (f"q 0 g {30 + number * 13} {height - 160} 72 92 re f"
                 f" {32 + number * 17} {height - 235} 39 38 re f Q\n").encode()
        objects.append(f"<< /Length {len(shape)} >>\nstream\n".encode() + shape + b"endstream")
    data = bytearray(b"%PDF-1.4\n")
    offsets = []
    for number, item in enumerate(objects, 1):
        offsets.append(len(data))
        data += f"{number} 0 obj\n".encode() + item + b"\nendobj\n"
    xref_offset = len(data)
    data += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
    for offset in offsets:
        data += f"{offset:010d} 00000 n \n".encode()
    data += (f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\n"
             f"startxref\n{xref_offset}\n%%EOF\n").encode()
    path.write_bytes(data)


def read_zjs(data):
    separator = b"@PJL ENTER LANGUAGE=ZJS\r\nJZJZ"
    pjl, content = data.split(separator, 1)
    position = 0
    pages = []
    pauses = []
    started = False
    ended = False
    page = None
    page_items = [3, 4, 5, 6, 7, 8, 9, 12, 13, 16, 17, 18, 23]
    while not ended:
        size, kind, count, reserved, signature = struct.unpack_from(">IIIHH", content, position)
        assert signature == 0x5a5a and 16 <= size <= len(content) - position
        payload = content[position + 16:position + size]
        if kind == 0:
            assert not started and count == 1 and reserved == 12
            assert payload == struct.pack(">IHBBI", 12, 1, 1, 0, 0)
            started = True
        elif kind == 1:
            assert started and page is None and not payload and count == 0
            ended = True
        elif kind == 2:
            assert started and page is None and count == len(page_items) and reserved == 12 * count
            items = {}
            for item, expected_id in zip(struct.iter_unpack(">IHBBI", payload), page_items, strict=True):
                item_length, item_id, item_type, param, value = item
                assert (item_length, item_id, item_type, param) == (12, expected_id, 1, 0)
                items[item_id] = value
            page = Page(items, b"")
        elif kind == 3:
            assert page is not None and page.jbig and not payload
            pages.append(page)
            page = None
        elif kind == 4:
            assert page is not None and not page.jbig and len(payload) == 20
            page.jbig = payload
        elif kind == 5:
            assert page is not None and page.jbig and payload
            page.jbig += payload
        elif kind == 6:
            assert page is not None and page.jbig and not payload
        elif kind == 11:
            assert page is None and pages and count == reserved == 0 and not payload
            pauses.append(len(pages))
        else:
            raise AssertionError(f"Unexpected ZjStream chunk {kind}")
        position += size
    assert content[position:] == b"\x1b%-12345X@PJL EOJ\r\n\x1b%-12345X"
    return pjl, pages, pauses


REVERSE_BITS = bytes(int(f"{value:08b}"[::-1], 2) for value in range(256))


def pixels(decoder, page, rotate=False):
    image = run([decoder], input=page.jbig)
    magic, dimensions, bitmap = image.split(b"\n", 2)
    width, height = map(int, dimensions.split())
    active = page.items[17]
    stride, visible = (width + 7) // 8, (active + 7) // 8
    assert magic == b"P4" and len(bitmap) == height * stride
    assert width == (active + 127) // 128 * 128 and height == page.items[18]
    if not rotate:
        return bitmap
    padding = bytes(stride - visible)
    shift = visible * 8 - active
    rows = (bitmap[y * stride:y * stride + visible] for y in range(height - 1, -1, -1))
    return b"".join((int.from_bytes(row.translate(REVERSE_BITS)[::-1], "big") << shift)
                    .to_bytes(visible, "big") + padding for row in rows)


def digest(decoder, page, rotate=False):
    return hashlib.sha256(pixels(decoder, page, rotate)).digest()


def main(filter_path, ppd, decoder):
    env = dict(os.environ, PPD=str(ppd))
    with TemporaryDirectory(prefix="m1132-print-") as temp_dir:
        work = Path(temp_dir)
        portrait = work / "portrait.pdf"
        landscape = work / "landscape.pdf"
        sample_pdf(portrait, 4)
        sample_pdf(landscape, 2, landscape=True)

        def raster(pdf=portrait, copies=1, **options):
            args = ["/usr/sbin/cupsfilter", "-p", str(ppd), "-m", "application/vnd.cups-raster",
                    "-n", str(copies)]
            for name, value in options.items():
                args += ["-o", f"{name}={value}"]
            return run(args + [str(pdf)])

        def convert(pdf=portrait, copies=1, **options):
            options_arg = " ".join(f"{key}={value}" for key, value in options.items())
            raw = raster(pdf, copies, **options)
            return read_zjs(run([filter_path, "42", "local", "Case\n\x1bTITLE", str(copies), options_arg],
                                input=raw, env=env))

        pjl, pages, pauses = convert()
        assert len(pages) == 4 and not pauses
        assert b"@PJL JOB NAME=CaseTITLE\r\n" in pjl and b"@PJL SET DENSITY = 3\r\n" in pjl
        assert all(page.items == {3: 9, 4: 1, 5: 7, 6: 1, 7: 1, 8: 600, 9: 600, 12: 4761, 13: 6816,
                                  16: 1, 17: 4761, 18: 6816, 23: 0} for page in pages)
        originals = [digest(decoder, page) for page in pages]
        rotated = [digest(decoder, page, True) for page in pages]
        assert len(set(originals + rotated)) == 8

        _, ordered, pauses = convert(copies=2, **{"page-ranges": "1-2", "Collate": "True"})
        assert not pauses and [digest(decoder, page) for page in ordered] == originals[:2] * 2
        assert all(page.items[4] == 1 for page in ordered)
        _, grouped, _ = convert(copies=2, **{"page-ranges": "1-2", "Collate": "False"})
        assert [digest(decoder, page) for page in grouped] == originals[:2]
        assert all(page.items[4] == 2 for page in grouped)
        print("PASS PDF → CUPS Raster → ZjStream and JBIG, collated and uncollated copies")

        _, long_edge, pauses = convert(sides="two-sided-long-edge")
        assert pauses == [2] and [digest(decoder, page) for page in long_edge] == [
            originals[0], originals[2], rotated[3], rotated[1]]
        assert [page.items[6] for page in long_edge] == [1, 1, 259, 1]
        _, short_edge, pauses = convert(Duplex="DuplexTumble", **{"page-ranges": "1-3"})
        assert pauses == [2] and len(short_edge) == 4
        assert [digest(decoder, short_edge[index]) for index in (0, 1, 3)] == [
            originals[0], originals[2], originals[1]]
        assert not any(pixels(decoder, short_edge[2])) and short_edge[2].items[6] == 259
        _, one_page, pauses = convert(sides="two-sided-long-edge", **{"page-ranges": "1"})
        assert not pauses and len(one_page) == 1 and digest(decoder, one_page[0]) == originals[0]
        _, duplex_copies, pauses = convert(copies=2, Duplex="DuplexNoTumble", **{"page-ranges": "1-2"})
        assert pauses == [1, 3] and [digest(decoder, page) for page in duplex_copies] == [
            originals[0], rotated[1], originals[0], rotated[1]]
        # Exercise the raster header by omitting the incoming job options.
        for binding, back in [("two-sided-long-edge", rotated[1]), ("two-sided-short-edge", originals[1])]:
            raw = raster(sides=binding, **{"page-ranges": "1-2"})
            _, from_header, pauses = read_zjs(run([filter_path, "42", "local", "Raster header", "1", ""],
                                                  input=raw, env=env))
            assert pauses == [1] and [digest(decoder, page) for page in from_header] == [originals[0], back]
            _, forced_simplex, pauses = read_zjs(run([filter_path, "42", "local", "Explicit simplex", "1",
                                                      "sides=one-sided"], input=raw, env=env))
            assert not pauses and [digest(decoder, page) for page in forced_simplex] == originals[:2]
        _, separate_backs, pauses = convert(**{"page-set": "even", "outputorder": "reverse"})
        assert not pauses and [digest(decoder, page) for page in separate_backs] == [originals[3], originals[1]]
        print("PASS manual duplex, long and short edges, odd and even documents, repeat sets and separate passes")

        for size, code in {"A4": 9, "Letter": 1, "Legal": 5, "Executive": 7, "A5": 11, "A6": 70,
                           "B5": 13, "Postcard": 43, "Env10": 20, "EnvDL": 27, "EnvC5": 28,
                           "EnvISOB5": 34, "EnvMonarch": 37}.items():
            pjl, size_pages, pauses = convert(PageSize=size, MediaType="Heavy", Density="5",
                                              **{"page-ranges": "1", "print-quality": "3"})
            assert b"@PJL SET DENSITY = 5\r\n" in pjl
            assert len(size_pages) == 1 and not pauses
            assert size_pages[0].items[3] == code and size_pages[0].items[6] == 262 and size_pages[0].items[23] == 1
        _, toner_save, _ = convert(EconoMode="True", **{"page-ranges": "1"})
        assert toner_save[0].items[23] == 1
        oriented = []
        for orientation in (3, 4, 5, 6):
            _, orientation_pages, _ = convert(**{"page-ranges": "1", "orientation-requested": orientation})
            assert len(orientation_pages) == 1 and orientation_pages[0].items[3] == 9
            oriented.append(digest(decoder, orientation_pages[0]))
        assert oriented[0] == originals[0] and len(set(oriented)) == 4
        _, landscape_pages, _ = convert(landscape, **{"orientation-requested": "4"})
        assert len(landscape_pages) == 2 and landscape_pages[0].items[3] == 9
        landscape_image = pixels(decoder, landscape_pages[0])
        assert 0 < sum(byte.bit_count() for byte in landscape_image) < 1000000
        assert digest(decoder, landscape_pages[0]) not in (originals[0], rotated[0])
        for binding, rotate in [("two-sided-long-edge", True), ("two-sided-short-edge", False)]:
            _, landscape_duplex, pauses = convert(landscape, sides=binding, **{"orientation-requested": "4"})
            assert pauses == [1]
            assert digest(decoder, landscape_duplex[0]) == digest(decoder, landscape_pages[0])
            assert digest(decoder, landscape_duplex[1]) == digest(decoder, landscape_pages[1], rotate)
        print("PASS 13 paper sizes, thick media, density, toner saving and four orientation settings")

        truncated = raster(**{"page-ranges": "1"})[:2000]
        result = subprocess.run([filter_path, "42", "local", "Bad raster", "1", ""], input=truncated,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        assert result.returncode == 1 and not result.stdout
        print("PASS truncated raster is rejected before emitting ZjStream")


if __name__ == "__main__":
    main(*map(lambda name: Path(name).resolve(), sys.argv[1:]))
