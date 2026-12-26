"""Check ActivityProbe PNGs with Pillow, independently of Swift view state.

Run with 'python Tests/test_activity_pixels.py path/to/validation'. These
assertions cover the native component boards, not an actual system Island.
"""
from io import BytesIO
from itertools import combinations, groupby
from math import cos, sin, tau
from pathlib import Path
import sys

from PIL import Image, ImageChops, ImageCms, ImageStat


def read(folder, name):
    with Image.open(folder / f"Activity{name}.png") as image:
        assert image.width == 390 * 3, (name, image.size)
        # Some simulators use Display P3. Compare text to its background
        # in sRGB, even when the colors came from separate render targets.
        if profile := image.info.get("icc_profile"):
            return ImageCms.profileToProfile(image.convert("RGB"), BytesIO(profile),
                                            ImageCms.createProfile("sRGB"), outputMode="RGB")
        return image.convert("RGB")


def runs(start, stop, sample, minimum):
    y = start
    for value, group in groupby(range(start, stop), key=sample):
        end = y + sum(1 for _ in group)
        if end - y >= minimum:
            yield value, y, end
        y = end


def delta(a, b):
    return sum(ImageStat.Stat(ImageChops.difference(a, b)).mean) / 3


def crop(image, x, y, side):
    # Ignore the border and rounded corners of each thumbnail.
    r = round(side * 0.33)
    return image.crop((x-r, y-r, x+r, y+r)).resize((24, 24))


def distance(a, b):
    return max(abs(x-y) for x, y in zip(a, b))


def luminance(rgb):
    def linear(c):
        c /= 255
        return c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4
    return sum(linear(c)*w for c, w in zip(rgb, (0.2126, 0.7152, 0.0722)))


def ink(image, bg, box, label):
    # Count opaque glyph interiors. Antialiased edge pixels can have any
    # contrast, so testing the average color of a region is misleading.
    area = image.crop(box)
    surface = luminance(bg) + 0.05
    count = 0
    for n, color in area.getcolors(area.width * area.height):
        level = luminance(color) + 0.05
        if max(surface, level) / min(surface, level) >= 4.5:
            count += n
    assert count >= 80, ("missing or low-contrast " + label, box, count)


def progress(image, top, bottom, inset, expected):
    # Locate a flat horizontal track, ignoring text, photos and dithering.
    # Its first half must match; the tail may be filled or empty. A 0%
    # placeholder is still an erroneous track in an unknown-size preview.
    px = image.load()
    bg = px[92, (top + bottom) // 2]
    def track(y):
        value = px[250, y]
        return (distance(value, bg) > 15 and
                all(distance(value, px[x, y]) < 8 for x in (135, 390, 560)) and
                distance(px[980, y], bg) > 12)
    tracks = [(a, b) for on, a, b in runs(top, bottom, track, 6) if on]
    assert len(tracks) == int(expected), ("unexpected progress track count", top, tracks)
    if not expected:
        return
    a, b = tracks[0]
    y = (a+b) // 2
    fill = px[250, y]
    right = image.width - inset
    ratio = sum(distance(fill, px[x, y]) < 10 for x in range(inset, right)) / (right-inset)
    assert abs(ratio - 0.79) < 0.015, ("batch progress", top, ratio)
    # All three boards put stage, byte count and file percentage on the
    # final line. Use the left side to find its baseline regardless of the
    # optional filename between the track and the last line.
    def has_text(y):
        return any(distance(px[x, y], bg) > 60 for x in range(110, 340, 3))
    rows = [(u, v) for on, u, v in runs(b, bottom, has_text, 10) if on]
    assert rows, ("missing current file caption", top)
    u, v = rows[-1]
    ink(image, bg, (105, u, 495, v), "current file stage")
    ink(image, bg, (810, u, 966, v), "current file bytes")
    ink(image, bg, (985, u, 1072, v), "current percentage")


def gallery(image):
    # A flat strip inside the 18 pt horizontal inset spans each card.
    px = image.load()
    cards = list(runs(180, image.height, lambda y: px[92, y], 160))
    assert len(cards) == 4, cards
    samples = []
    for i, (bg, start, end) in enumerate(cards):
        assert end - start <= 160 * 3, ("oversized Lock Screen layout", start, end)
        progress(image, start, end, 102, i == 0)
        # Locate the image within its header, independent of card height.
        def drawn(y):
            return max(abs(a-b) for a, b in zip(px[150, y], bg)) > 2
        regions = [(a, b) for on, a, b in runs(start, end, drawn, 80) if on]
        assert len(regions) == 1, (start, end, regions)
        a, b = regions[0]
        assert 93 <= b - a <= 99, (a, b)
        if i == 0:
            ink(image, bg, (360, a-10, 660, a+36), "completed item count")
            ink(image, bg, (907, a, 1070, b), "overall percentage")
            ink(image, bg, (234, a+43, 700, b+6), "file name")
        if i == 1:
            ink(image, bg, (892, b+5, 1070, end), "completion time")
        sample = crop(image, 150, (a+b)//2, 96)
        assert max(ImageStat.Stat(sample).stddev) > 19
        assert len(sample.getcolors(576)) > 160, "expected a photo, not a symbol"
        samples.append(sample)
    assert min(delta(a, b) for a, b in combinations(samples, 2)) > 20, "repeated artwork"
    return samples


def island(image, active, complete):
    px = image.load()
    # The compact capsule has an uninterrupted black center, 38 points tall.
    black = runs(0, image.height, lambda y: max(px[480, y]) < 3, 108)
    y = next(((a+b)//2 for on, a, b in black if on and b-a <= 117), None)
    assert y is not None, "compact capsule missing"
    assert delta(crop(image, 170, y, 75), active) < 16, "compact preview"
    assert delta(crop(image, 846, y, 54), active) < 20, "minimal preview"
    trailing = image.crop((588, y-38, 714, y+38))
    assert sum(trailing.convert("L").histogram()[150:]) > 150, "compact progress label missing"
    for x in (846, 1008):
        # Sample the centerline of the 26 pt x 2.5 pt circular progress track.
        angles = (tau * i / 180 for i in range(180))
        filled = sum(max(px[round(x+35.25*cos(a)), round(y+35.25*sin(a))]) > 140
                     for a in angles) / 180
        assert abs(filled - 0.79) < 0.065, ("minimal/limited-width progress", x, filled)
    # Two running headers, the completed header, then the Lock Screen card.
    # Match in reading order, skipping away from a hit to avoid reusing it.
    start = y + 170
    for i, (x, expected) in enumerate(((144, active), (144, active), (144, complete), (150, active))):
        match = next((cy for cy in range(start, image.height-48, 3)
                      if delta(crop(image, x, cy, 96), expected) < 14), None)
        assert match is not None, ("missing expanded or Lock Screen artwork", start)
        # The strip at x = 92 never crosses an image, title or progress bar.
        bg = px[92, match]
        end = next((cy for cy in range(match, image.height) if distance(px[92, cy], bg) > 3), image.height)
        progress(image, match-40, end, 102 if i == 3 else 96, i in (0, 3))
        if i == 0:
            ink(image, bg, (415, match+53, 755, match+115), "expanded batch count")
        if i in (0, 1):
            ink(image, bg, (877, match-44, 1074, match+44), "expanded progress or bytes")
        start = match + 180


def verify(folder):
    dark, light = (gallery(read(folder, mode)) for mode in ("Dark", "Light"))
    assert max(delta(a, b) for a, b in zip(dark, light)) < 12, "theme-dependent thumbnails"
    print("PASS: four distinct Lock Screen thumbnails match across appearances")
    island(read(folder, "Island"), dark[0], dark[1])
    print("PASS: compact, minimal and expanded thumbnails, compact label and both 79% rings")
    print("PASS: 79% bars, no placeholder bars, separate file readouts and caption contrast")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
