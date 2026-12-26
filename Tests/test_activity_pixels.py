"""Check ActivityProbe PNGs with Pillow, independently of Swift view state.

Run with 'python Tests/test_activity_pixels.py path/to/validation'. These
assertions cover the native component boards, not an actual system Island.
"""
from itertools import combinations, groupby
from math import cos, sin, tau
from pathlib import Path
import sys

from PIL import Image, ImageChops, ImageStat


def read(folder, name):
    with Image.open(folder / f"Activity{name}.png") as image:
        assert image.width == 390 * 3, (name, image.size)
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


def gallery(image):
    # A flat strip inside the 18 pt horizontal inset spans each card.
    px = image.load()
    cards = list(runs(180, image.height, lambda y: px[92, y], 160))
    assert len(cards) == 4, cards
    samples = []
    for bg, start, end in cards:
        # Locate the image within its header, independent of card height.
        def drawn(y):
            return max(abs(a-b) for a, b in zip(px[150, y], bg)) > 2
        regions = [(a, b) for on, a, b in runs(start, end, drawn, 80) if on]
        assert len(regions) == 1, (start, end, regions)
        a, b = regions[0]
        assert 93 <= b - a <= 99, (a, b)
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
    for x, expected in ((144, active), (144, active), (144, complete), (150, active)):
        match = next((cy for cy in range(start, image.height-48, 3)
                      if delta(crop(image, x, cy, 96), expected) < 14), None)
        assert match is not None, ("missing expanded or Lock Screen artwork", start)
        start = match + 180


def verify(folder):
    dark, light = (gallery(read(folder, mode)) for mode in ("Dark", "Light"))
    assert max(delta(a, b) for a, b in zip(dark, light)) < 12, "theme-dependent thumbnails"
    print("PASS: four distinct Lock Screen thumbnails match across appearances")
    island(read(folder, "Island"), dark[0], dark[1])
    print("PASS: compact, minimal and expanded thumbnails, compact label and both 79% rings")


if __name__ == "__main__":
    verify(Path(sys.argv[1]))
