"""Decode a ClaudeChat beacon from a game screenshot.

The addon draws a request as a grid of grey cells in the top-left corner of
the screen (see Transport.lua for the layout) and takes a screenshot. Each
cell holds one of four grey levels. The cell size in pixels is not known in
advance, and the image may be a JPEG, so the decoder measures the cell size
from the finder pattern, reads the grey levels the four calibration cells
actually came out as, and samples every other cell at its centre.
"""

from __future__ import annotations

import zlib

from PIL import Image

PROTO = 1
HEADER = 48  # cells before the payload
FINDER_RUNS = (1, 1, 1, 1, 2)  # widths, in cells, of the finder's first runs: light dark light dark light
SEARCH = 64  # how far from the corner, in pixels, the grid may start
MAX_PAYLOAD = 200_000


class BeaconError(Exception):
    """The image holds a beacon, but its payload could not be recovered."""


def _finder_candidates(row: bytes):
    """Yield (x, unit) wherever a pixel row reads like the finder pattern."""
    n = len(row)
    x = 0
    while x < min(n, SEARCH):
        if row[x] <= 128:
            x += 1
            continue
        runs, i, light = [], x, True
        while i < n and len(runs) < len(FINDER_RUNS):
            j = i
            while j < n and (row[j] > 128) == light:
                j += 1
            runs.append(j - i)
            i, light = j, not light
        if len(runs) == len(FINDER_RUNS) and i < n:
            # The first light run may be longer than a cell if whatever is
            # left of the grid is bright too, so the cell size comes from
            # the other runs and the grid's left edge from where it ends.
            unit = sum(runs[1:]) / sum(FINDER_RUNS[1:])
            slack = max(1.0, unit * 0.35)
            fits = all(abs(r - unit * m) <= slack for r, m in zip(runs[1:], FINDER_RUNS[1:]))
            if unit >= 1.8 and fits and runs[0] >= unit - slack:
                yield max(0, round(x + runs[0] - unit)), unit
        x += max(runs[0], 1)


class _Grid:
    def __init__(self, image: Image.Image, x0: float, y0: float, unit: float):
        self.px = image.load()
        self.width, self.height = image.size
        self.x0, self.y0, self.unit = x0, y0, unit
        self.cols = HEADER  # until the header says otherwise
        self.cuts = (64, 128, 192)

    def _span(self, centre: float, limit: int):
        """Pixels in the middle of a cell, away from its blurred edges."""
        reach = self.unit * 0.3
        first, last = int(centre - reach + 0.5), int(centre + reach - 0.5)
        if last < first:
            first = last = int(centre)
        return [v for v in range(first, last + 1) if 0 <= v < limit]

    def grey(self, index: int) -> float:
        """Average brightness at the centre of the cell at this position."""
        row, col = divmod(index, self.cols)
        xs = self._span(self.x0 + (col + 0.5) * self.unit, self.width)
        ys = self._span(self.y0 + (row + 0.5) * self.unit, self.height)
        if not xs or not ys:
            raise BeaconError("grid runs off the edge of the screenshot")
        return sum(self.px[x, y] for x in xs for y in ys) / (len(xs) * len(ys))

    def level(self, index: int) -> int:
        g = self.grey(index)
        a, b, c = self.cuts
        return 0 if g < a else 1 if g < b else 2 if g < c else 3

    def number(self, start: int, width: int) -> int:
        value = 0
        for i in range(start, start + width):
            value = value * 4 + self.level(i)
        return value


def _try_decode(image: Image.Image, x0: float, y0: float, unit: float):
    """Return (payload, None), or (None, reason) with reason None when the
    header does not look like one of ours at all."""
    grid = _Grid(image, x0, y0, unit)
    try:
        greys = [grid.grey(i) for i in range(8, 12)]
        if not all(b - a >= 20 for a, b in zip(greys, greys[1:])):
            return None, None
        grid.cuts = tuple((a + b) / 2 for a, b in zip(greys, greys[1:]))
        if [grid.level(i) for i in range(8)] != [3, 0, 3, 0, 3, 3, 0, 0]:
            return None, None
        version, cols, length, checksum = grid.number(12, 2), grid.number(14, 6), grid.number(20, 10), grid.number(30, 16)
        if version != PROTO or cols < HEADER or length > MAX_PAYLOAD:
            return None, None
        grid.cols = cols
        data = bytearray(length)
        index = HEADER
        for i in range(length):
            data[i] = grid.number(index, 4)
            index += 4
    except BeaconError as error:
        return None, str(error)
    if zlib.adler32(bytes(data)) != checksum:
        return None, "checksum mismatch"
    return bytes(data), None


def decode(path) -> bytes | None:
    """Return the payload carried by the screenshot at `path`.

    Returns None when the image is an ordinary screenshot, and raises
    BeaconError when it holds a beacon that cannot be read.
    """
    with Image.open(path) as opened:
        image = opened.convert("L")
    width, height = image.size
    failure = None
    # Rows are searched from the top, so the first row in which the finder
    # reads correctly is the grid's top edge. A row of the scene above that
    # merely resembles the finder fails the header check and is skipped.
    for y0 in range(min(height, SEARCH)):
        row = image.crop((0, y0, min(width, 4096), y0 + 1)).tobytes()
        for x0, measured in _finder_candidates(row):
            # Cells are normally a whole number of pixels. If the image was
            # scaled they are not, and the short finder only gives a rough
            # measure, so nearby sizes are tried until the checksum agrees.
            units = [float(round(measured)), measured]
            units += [measured + step * 0.02 for step in range(-15, 16)]
            for unit in units:
                if unit < 1.8:
                    continue
                payload, reason = _try_decode(image, x0, y0, unit)
                if payload is not None:
                    return payload
                failure = failure or reason
    if failure:
        raise BeaconError(failure)
    return None
