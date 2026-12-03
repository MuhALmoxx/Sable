#!/usr/bin/env python3
"""Generates the image-subtitle fixtures (called from make_fixtures.sh; no third-party material).

Renders the lines of src/sample.en.srt with Liberation Sans Bold (white fill, black outline, like
real discs), writes a Blu-ray PGS stream with the small encoder below and lets ffmpeg turn a
plain copy of the same pictures into DVD VobSub (`dvdsub`) and mux everything:

  UITestFixtures/night-roof.pgs.mkv   video + first audio track of night-roof.mkv (stream copy),
                                      track 3 "English" S_HDMV/PGS (default),
                                      track 4 "English (DVD)" S_VOBSUB; no text subtitle tracks
  UITestFixtures/night-roof.pgs.json  manifest: every cue's start, end, text and picture sizes, per track
                                      (the cues as a decoder delivers them: fades and re-draws merged)
  ../Packages/SableKit/Tests/SubtitleKitTests/Fixtures/night-roof.pgs-subs.mkv
                                      the two subtitle tracks only (same track numbers 3 and 4)
  ../Packages/SableKit/Tests/SubtitleKitTests/Fixtures/night-roof.pgs.json   the same manifest

What the PGS track exercises (1920x1080, BT.709, as on a Blu-ray):
  cue 2  two text rows in one picture
  cue 3  fades in: shown at 25 % opacity, then three palette-only updates (50 %, 75 %, 100 %)
  cue 4  the italic line; cut short by cue 5, which replaces it without a clearing display set
         (sample.en.srt overlaps them; pictures cannot overlap on one PGS plane)
  cue 5  re-drawn mid-display by an acquisition point (same object sent again)
  cue 6  two separate pictures (two objects in two windows, listed bottom one first)
  cue 7  its object is loaded half a second early by a display set that shows nothing, then shown
         by a display set without object data (object reuse inside an epoch)
  cue 9  object data split over three ODS segments
The VobSub track (720x480, small text, four colours) has one packet per cue.

Requires: python3, Pillow, ffmpeg/ffprobe, Liberation Sans Bold (+ Bold Italic).
"""
import json
import os
import re
import shutil
import struct
import subprocess
import sys

from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
OUT_UI = os.path.join(HERE, "UITestFixtures")
OUT_UNIT = os.path.join(HERE, "..", "Packages", "SableKit", "Tests", "SubtitleKitTests", "Fixtures")
WORK = os.path.join(HERE, ".work-image-subs")
SOURCE_VIDEO = os.path.join(OUT_UI, "night-roof.mkv")
FONT = "/usr/share/fonts/liberation/LiberationSans-Bold.ttf"
FONT_ITALIC = "/usr/share/fonts/liberation/LiberationSans-BoldItalic.ttf"

FRAME = 1.0 / 24.0
PGS_TRACK, VOBSUB_TRACK = 3, 4
EFFECTS = {3: "fade-in", 5: "redraw", 6: "two-pictures", 7: "preloaded", 9: "split-ods"}


# ---------------------------------------------------------------------------------------------
# Cues

def parse_srt(path):
    cues = []
    for block in re.split(r"\n\s*\n", open(path, encoding="utf-8").read().strip()):
        lines = block.strip().split("\n")
        m = re.match(r"(\d\d):(\d\d):(\d\d),(\d\d\d) --> (\d\d):(\d\d):(\d\d),(\d\d\d)", lines[1])
        v = [int(x) for x in m.groups()]
        start = v[0] * 3600 + v[1] * 60 + v[2] + v[3] / 1000
        end = v[4] * 3600 + v[5] * 60 + v[6] + v[7] / 1000
        rows = []
        for raw in lines[2:]:
            italic = "<i>" in raw
            rows.append((re.sub(r"</?i>", "", raw).strip(), italic))
        cues.append({"number": int(lines[0]), "start": start, "end": end, "rows": rows})
    # One plane: a picture ends where the next one starts.
    for a, b in zip(cues, cues[1:]):
        a["end"] = min(a["end"], b["start"])
    return cues


# ---------------------------------------------------------------------------------------------
# Rendering: white fill, black outline, anti-aliased; returned as palette indices.

ALPHA_LEVELS, GREY_LEVELS = 8, 8


class Style:
    def __init__(self, width, height, font_size, stroke, bottom_margin, top_margin):
        self.width, self.height = width, height
        self.font = ImageFont.truetype(FONT, font_size)
        self.italic = ImageFont.truetype(FONT_ITALIC, font_size)
        self.stroke = stroke
        self.line_step = round(font_size * 1.22)
        self.bottom_margin, self.top_margin = bottom_margin, top_margin
        self.bt709 = height >= 600


def render_rows(rows, style):
    """-> (fill, cover): two 'L' images of the same size, tightly cropped around the text."""
    pieces = []
    for text, italic in rows:
        font = style.italic if italic else style.font
        l, t, r, b = font.getbbox(text, stroke_width=style.stroke)
        pieces.append((text, font, l, r - l))
    ascent, descent = style.font.getmetrics()
    row_height = ascent + descent + 2 * style.stroke
    width = max(p[3] for p in pieces) + 8
    height = style.line_step * (len(rows) - 1) + row_height + 8
    fill = Image.new("L", (width, height), 0)
    cover = Image.new("L", (width, height), 0)
    for i, (text, font, l, w) in enumerate(pieces):
        x = (width - w) // 2 - l
        y = 4 + i * style.line_step
        ImageDraw.Draw(fill).text((x, y), text, font=font, fill=255)
        ImageDraw.Draw(cover).text((x, y), text, font=font, fill=255, stroke_width=style.stroke, stroke_fill=255)
    box = cover.getbbox()
    return fill.crop(box), cover.crop(box)


def to_indices(fill, cover):
    """Palette index per pixel: 0 = transparent, else 1 + (alpha level - 1) * GREY_LEVELS + grey level."""
    w, h = cover.size
    f, c = fill.tobytes(), cover.tobytes()
    out = bytearray(w * h)
    for i in range(w * h):
        aq = (c[i] * ALPHA_LEVELS + 127) // 255
        if aq:
            out[i] = 1 + (aq - 1) * GREY_LEVELS + (f[i] * (GREY_LEVELS - 1) + 127) // 255
    return w, h, bytes(out)


def palette_entries(style, opacity=1.0):
    """[(index, Y, Cr, Cb, alpha)]: greys from black (outline) to white (fill), limited range."""
    entries = [(0, 16, 128, 128, 0)]
    for aq in range(1, ALPHA_LEVELS + 1):
        for gq in range(GREY_LEVELS):
            grey = gq / (GREY_LEVELS - 1)
            alpha = round(255 * aq / ALPHA_LEVELS * opacity)
            entries.append((1 + (aq - 1) * GREY_LEVELS + gq, round(16 + 219 * grey), 128, 128, alpha))
    return entries


# ---------------------------------------------------------------------------------------------
# PGS encoder (segments as in a .sup file: "PG", PTS, DTS, type, size, payload)

PCS, WDS, PDS, ODS, END = 0x16, 0x17, 0x14, 0x15, 0x80
EPOCH_START, ACQUISITION_POINT, NORMAL = 0x80, 0x40, 0x00


def rle_encode(w, h, indices):
    out = bytearray()
    for y in range(h):
        row = indices[y * w:(y + 1) * w]
        x = 0
        while x < w:
            colour = row[x]
            run = 1
            while x + run < w and row[x + run] == colour and run < 16383:
                run += 1
            if colour == 0:
                out += bytes([0, run]) if run < 64 else bytes([0, 0x40 | run >> 8, run & 0xFF])
            elif run < 3:
                out += bytes([colour]) * run
            elif run < 64:
                out += bytes([0, 0x80 | run, colour])
            else:
                out += bytes([0, 0xC0 | run >> 8, run & 0xFF, colour])
            x += run
        out += b"\x00\x00"
    return bytes(out)


class PGSWriter:
    def __init__(self, style):
        self.style = style
        self.data = bytearray()
        self.composition = 0

    def _segment(self, t, kind, payload):
        self.data += b"PG" + struct.pack(">IIBH", round(t * 90000), 0, kind, len(payload)) + payload

    def display_set(self, t, state, shown, windows, palette=None, palette_version=0, palette_update=False,
                    objects=(), ods_parts=1):
        """shown: [(object id, window id, x, y)]; windows: [(id, x, y, w, h)];
        objects: [(object id, w, h, rle)] to (re)define."""
        s = self.style
        payload = struct.pack(">HHBHBBBB", s.width, s.height, 0x10, self.composition, state,
                              0x80 if palette_update else 0, 0, len(shown))
        for object_id, window_id, x, y in shown:
            payload += struct.pack(">HBBHH", object_id, window_id, 0, x, y)
        self._segment(t, PCS, payload)
        self.composition += 1
        if not palette_update:
            payload = bytes([len(windows)])
            for window_id, x, y, w, h in windows:
                payload += struct.pack(">BHHHH", window_id, x, y, w, h)
            self._segment(t, WDS, payload)
        if palette is not None:
            payload = bytes([0, palette_version])
            for entry in palette:
                payload += bytes(entry)
            self._segment(t, PDS, payload)
        for object_id, w, h, rle in objects:
            chunk = -(-len(rle) // ods_parts)
            parts = [rle[i:i + chunk] for i in range(0, len(rle), chunk)]
            for i, part in enumerate(parts):
                flags = (0x80 if i == 0 else 0) | (0x40 if i == len(parts) - 1 else 0)
                payload = struct.pack(">HBB", object_id, 0, flags)
                if i == 0:
                    payload += struct.pack(">I", len(rle) + 4)[1:] + struct.pack(">HH", w, h)
                self._segment(t, ODS, payload + part)
        self._segment(t, END, b"")


def place(pictures, style):
    """Bottom-centred stack of pictures -> [(x, y, w, h, indices)] (top one first)."""
    placed = []
    bottom = style.height - style.bottom_margin
    for w, h, indices in reversed(pictures):
        placed.insert(0, ((style.width - w) // 2, bottom - h, w, h, indices))
        bottom -= h + max(2, style.line_step - h)
    return placed


def write_pgs(cues, style, path, effects):
    writer = PGSWriter(style)
    for cue in cues:
        effect = effects.get(cue["number"])
        groups = [[row] for row in cue["rows"]] if effect == "two-pictures" else [cue["rows"]]
        placed = place([to_indices(*render_rows(rows, style)) for rows in groups], style)
        cue["pictures"] = [(w, h) for _, _, w, h, _ in placed]
        # Object 0 is the bottom picture, so a decoder has to order the pictures by position.
        order = list(reversed(range(len(placed))))
        windows = [(n, placed[i][0], placed[i][1], placed[i][2], placed[i][3]) for n, i in enumerate(order)]
        shown = [(n, n, placed[i][0], placed[i][1]) for n, i in enumerate(order)]
        objects = [(n, placed[i][2], placed[i][3], rle_encode(*placed[i][2:])) for n, i in enumerate(order)]
        start, end = cue["start"], cue["end"]
        if effect == "fade-in":
            writer.display_set(start, EPOCH_START, shown, windows, palette_entries(style, 0.25), objects=objects)
            for step, opacity in enumerate((0.5, 0.75, 1.0), start=1):
                writer.display_set(start + step * FRAME, NORMAL, shown, windows, palette_entries(style, opacity),
                                   palette_version=step, palette_update=True)
        elif effect == "preloaded":
            writer.display_set(start - 0.5, EPOCH_START, [], windows, palette_entries(style), objects=objects)
            writer.display_set(start, NORMAL, shown, windows)
        elif effect == "redraw":
            writer.display_set(start, EPOCH_START, shown, windows, palette_entries(style), objects=objects)
            writer.display_set(start + 1.0, ACQUISITION_POINT, shown, windows, palette_entries(style), objects=objects)
        else:
            writer.display_set(start, EPOCH_START, shown, windows, palette_entries(style), objects=objects,
                               ods_parts=3 if effect == "split-ods" else 1)
        following = next((c for c in cues if c["number"] == cue["number"] + 1), None)
        if following is None or following["start"] > end:
            writer.display_set(end, NORMAL, [], windows)
    with open(path, "wb") as f:
        f.write(writer.data)


# ---------------------------------------------------------------------------------------------
# Matroska helpers (just enough EBML to check and renumber what ffmpeg wrote)

MASTERS = {0x18538067, 0x1549A966, 0x1654AE6B, 0xAE, 0x1F43B675, 0xA0, 0x1C53BB6B, 0xBB, 0xB7}


def read_vint(data, p, keep_marker):
    first = data[p]
    length = 8 - first.bit_length() + 1
    value = first if keep_marker else first & (0xFF >> length)
    for k in range(1, length):
        value = value << 8 | data[p + k]
    return value, length


def walk(data, start, end, visit):
    p = start
    while p < end:
        element_id, id_length = read_vint(data, p, True)
        size, size_length = read_vint(data, p + id_length, False)
        body = p + id_length + size_length
        visit(element_id, body, size)
        if element_id in MASTERS:
            walk(data, body, body + size, visit)
        p = body + size


def matroska_tracks(path):
    """-> {track number: {"codec": CodecID, "name": Name, "blocks": count}}"""
    data = open(path, "rb").read()
    tracks, current = {}, {}

    def visit(element_id, body, size):
        if element_id == 0xAE:
            current.clear()
        elif element_id == 0xD7:
            current["number"] = int.from_bytes(data[body:body + size], "big")
            tracks[current["number"]] = {"codec": "", "name": "", "blocks": 0}
        elif element_id == 0x86:
            tracks[current["number"]]["codec"] = data[body:body + size].decode()
        elif element_id == 0x536E:
            tracks[current["number"]]["name"] = data[body:body + size].decode()
        elif element_id in (0xA1, 0xA3):
            tracks[read_vint(data, body, False)[0]]["blocks"] += 1

    walk(data, 0, len(data), visit)
    return tracks


def matroska_blocks(path, track):
    """-> [(start in seconds, BlockDuration in seconds or None, payload)] of one track (no lacing)."""
    data = open(path, "rb").read()
    state = {"scale": 1_000_000, "cluster": 0, "pending": None}
    blocks = []

    def flush():
        if state["pending"]:
            blocks.append(tuple(state["pending"]))
            state["pending"] = None

    def visit(element_id, body, size):
        if element_id == 0x2AD7B1:
            state["scale"] = int.from_bytes(data[body:body + size], "big")
        elif element_id == 0xE7:
            flush()
            state["cluster"] = int.from_bytes(data[body:body + size], "big")
        elif element_id in (0xA0, 0xA3):
            flush()
        if element_id in (0xA1, 0xA3):
            number, length = read_vint(data, body, False)
            if number == track:
                relative = struct.unpack(">h", data[body + length:body + length + 2])[0]
                seconds = (state["cluster"] + relative) * state["scale"] / 1e9
                state["pending"] = [seconds, None, data[body + length + 3:body + size]]
        elif element_id == 0x9B and state["pending"]:
            state["pending"][1] = int.from_bytes(data[body:body + size], "big") * state["scale"] / 1e9

    walk(data, 0, len(data), visit)
    flush()
    return blocks


def subpicture_facts(unit):
    """One DVD subpicture unit -> (start delay, stop delay or None, (x, y, width, height))."""
    position = struct.unpack(">H", unit[2:4])[0]
    start = stop = area = None
    while True:
        date, following = struct.unpack(">HH", unit[position:position + 4])
        p = position + 4
        while p < len(unit):
            command = unit[p]
            p += 1
            if command in (0x00, 0x01):
                start = date if start is None else start
            elif command == 0x02:
                stop = date if stop is None else stop
            elif command in (0x03, 0x04):
                p += 2
            elif command == 0x05:
                b = unit[p:p + 6]
                x1, x2 = b[0] << 4 | b[1] >> 4, (b[1] & 15) << 8 | b[2]
                y1, y2 = b[3] << 4 | b[4] >> 4, (b[4] & 15) << 8 | b[5]
                area = (x1, y1, x2 - x1 + 1, y2 - y1 + 1)
                p += 6
            elif command == 0x06:
                p += 4
            else:
                break
        if following <= position:
            break
        position = following
    unit_time = 1024 / 90000
    return start * unit_time, None if stop is None else stop * unit_time, area


def renumber_tracks(path, mapping):
    """Rewrites TrackNumber, block headers and CueTrack in place (all values stay one byte)."""
    data = bytearray(open(path, "rb").read())

    def visit(element_id, body, size):
        if element_id in (0xD7, 0xF7) and size == 1:
            data[body] = mapping.get(data[body], data[body])
        elif element_id in (0xA1, 0xA3):
            number = data[body] & 0x7F
            assert data[body] & 0x80, "track numbers above 126 are not expected here"
            data[body] = 0x80 | mapping.get(number, number)

    walk(data, 0, len(data), visit)
    with open(path, "wb") as f:
        f.write(data)


# ---------------------------------------------------------------------------------------------

def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *args], check=True)


def main():
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)
    os.makedirs(OUT_UNIT, exist_ok=True)
    cues = parse_srt(os.path.join(HERE, "src", "sample.en.srt"))

    bluray = Style(1920, 1080, font_size=54, stroke=3, bottom_margin=90, top_margin=90)
    dvd = Style(720, 480, font_size=26, stroke=2, bottom_margin=36, top_margin=36)
    pgs_sup = os.path.join(WORK, "bluray.sup")
    dvd_sup = os.path.join(WORK, "dvd.sup")
    write_pgs(cues, bluray, pgs_sup, EFFECTS)
    pgs_pictures = [c["pictures"] for c in cues]
    # ffmpeg's dvdsub encoder joins the pictures of a display set into one; no effects here.
    write_pgs(cues, dvd, dvd_sup, {})

    vobsub = os.path.join(WORK, "dvd.mkv")
    # -copyts: ffmpeg would otherwise move every input's first timestamp to zero.
    ffmpeg("-copyts", "-fix_sub_duration", "-i", dvd_sup, "-map", "0:0", "-c:s", "dvdsub", "-s", "720x480",
           "-fflags", "+bitexact", vobsub)

    ui = os.path.join(OUT_UI, "night-roof.pgs.mkv")
    ffmpeg("-copyts", "-i", SOURCE_VIDEO, "-i", pgs_sup, "-i", vobsub,
           "-map", "0:v:0", "-map", "0:a:0", "-map", "1:0", "-map", "2:0", "-c", "copy",
           "-map_metadata", "-1", "-map_chapters", "-1", "-fflags", "+bitexact",
           "-metadata", "title=Night Roof (PGS)",
           "-metadata:s:a:0", "language=eng", "-metadata:s:a:0", "title=Dialogue",
           "-metadata:s:s:0", "language=eng", "-metadata:s:s:0", "title=English", "-disposition:s:0", "default",
           "-metadata:s:s:1", "language=eng", "-metadata:s:s:1", "title=English (DVD)", "-disposition:s:1", "0",
           ui)
    unit = os.path.join(OUT_UNIT, "night-roof.pgs-subs.mkv")
    ffmpeg("-copyts", "-i", ui, "-map", "0:s", "-c", "copy", "-fflags", "+bitexact", "-metadata", "title=Night Roof (PGS)", unit)
    renumber_tracks(unit, {1: PGS_TRACK, 2: VOBSUB_TRACK})

    # Checks: codec ids, names, numbers, one VobSub packet per cue.
    for path in (ui, unit):
        tracks = matroska_tracks(path)
        assert tracks[PGS_TRACK]["codec"] == "S_HDMV/PGS" and tracks[PGS_TRACK]["name"] == "English", tracks
        assert tracks[VOBSUB_TRACK]["codec"] == "S_VOBSUB" and tracks[VOBSUB_TRACK]["name"] == "English (DVD)", tracks
        assert tracks[VOBSUB_TRACK]["blocks"] == len(cues), tracks
        assert not any(t["codec"].startswith("S_TEXT") for t in tracks.values()), tracks
        probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "s", "-show_entries", "stream=codec_name",
                                "-of", "csv=p=0", path], check=True, capture_output=True, text=True).stdout.split()
        assert probe == ["hdmv_pgs_subtitle", "dvd_subtitle"], probe

    # The VobSub pictures as ffmpeg coded them (sizes for the manifest), and their times.
    dvd_pictures = []
    for cue, (start, duration, spu) in zip(cues, matroska_blocks(unit, VOBSUB_TRACK)):
        start_delay, stop_delay, (_, _, width, height) = subpicture_facts(spu)
        end = start + (stop_delay if stop_delay is not None else duration)
        assert abs(start + start_delay - cue["start"]) < FRAME / 2 and abs(end - cue["end"]) < FRAME / 2, (cue, start, end)
        dvd_pictures.append([(width, height)])

    def manifest_cues(pictures):
        return [{"start": round(c["start"], 3), "end": round(c["end"], 3),
                 "text": "\n".join(text for text, _ in c["rows"]),
                 "pictures": [{"width": w, "height": h} for w, h in p]} for c, p in zip(cues, pictures)]

    manifest = {"tracks": [
        {"codec": "pgs", "trackNumber": PGS_TRACK, "name": "English", "canvasWidth": bluray.width,
         "canvasHeight": bluray.height, "cues": manifest_cues(pgs_pictures)},
        {"codec": "vobsub", "trackNumber": VOBSUB_TRACK, "name": "English (DVD)", "canvasWidth": dvd.width,
         "canvasHeight": dvd.height, "cues": manifest_cues(dvd_pictures)},
    ]}
    for path in (os.path.join(OUT_UI, "night-roof.pgs.json"), os.path.join(OUT_UNIT, "night-roof.pgs.json")):
        with open(path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=1)
            f.write("\n")
    shutil.rmtree(WORK)
    for path in (ui, unit):
        print(f"{os.path.getsize(path):>8} {os.path.relpath(path, HERE)}")


if __name__ == "__main__":
    sys.exit(main())
