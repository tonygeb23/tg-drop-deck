"""What goes on the screen, for a show that is mostly sound.

YouTube refuses an ingest with no video track. That is the only reason this
file exists: a radio show has no picture and still has to send one. So the
question is not "what video does the presenter want", it is "what is the least
this can be while still being worth looking at", and the answer is a card with
the station name and what is playing on it.

Three kinds of picture, and a camera is only one of them:

    Card      drawn here, from the station name and the current title.
    Image     the user's own artwork, scaled and letterboxed.
    Camera    a real camera. See `camera.py`.

Every source answers the same question: `frame(width, height)` gives back an
RGB array of exactly that size, and never raises. A source that cannot produce
a picture returns the last one that worked, or black. **A picture that fails
must not take the show off the air**, which is the same rule the microphone and
the sound cards already follow.

Nothing here talks to wx. The card is drawn with numpy so it can be rendered
and checked in a test with no display attached, which is how `tests/test_video.py`
proves the title really reaches the screen.
"""
from __future__ import annotations

import os
import threading
import time

import numpy as np

from . import colours
from . import constants as C

try:
    import av
except Exception:      # pragma: no cover - PyAV missing is a real state
    av = None


# ---------------------------------------------------------------------------
# Text, without a font file
# ---------------------------------------------------------------------------

#: A five by seven bitmap font, enough for a station name and a song title.
#: Drawn here rather than loaded because a font file is one more thing to
#: bundle, one more licence to honour, and one more thing to go missing. The
#: card is not typography, it is a legible caption.
_GLYPHS = {
    " ": ("00000", "00000", "00000", "00000", "00000", "00000", "00000"),
    "A": ("01110", "10001", "10001", "11111", "10001", "10001", "10001"),
    "B": ("11110", "10001", "10001", "11110", "10001", "10001", "11110"),
    "C": ("01110", "10001", "10000", "10000", "10000", "10001", "01110"),
    "D": ("11110", "10001", "10001", "10001", "10001", "10001", "11110"),
    "E": ("11111", "10000", "10000", "11110", "10000", "10000", "11111"),
    "F": ("11111", "10000", "10000", "11110", "10000", "10000", "10000"),
    "G": ("01110", "10001", "10000", "10111", "10001", "10001", "01111"),
    "H": ("10001", "10001", "10001", "11111", "10001", "10001", "10001"),
    "I": ("01110", "00100", "00100", "00100", "00100", "00100", "01110"),
    "J": ("00111", "00010", "00010", "00010", "00010", "10010", "01100"),
    "K": ("10001", "10010", "10100", "11000", "10100", "10010", "10001"),
    "L": ("10000", "10000", "10000", "10000", "10000", "10000", "11111"),
    "M": ("10001", "11011", "10101", "10101", "10001", "10001", "10001"),
    "N": ("10001", "11001", "10101", "10011", "10001", "10001", "10001"),
    "O": ("01110", "10001", "10001", "10001", "10001", "10001", "01110"),
    "P": ("11110", "10001", "10001", "11110", "10000", "10000", "10000"),
    "Q": ("01110", "10001", "10001", "10001", "10101", "10010", "01101"),
    "R": ("11110", "10001", "10001", "11110", "10100", "10010", "10001"),
    "S": ("01111", "10000", "10000", "01110", "00001", "00001", "11110"),
    "T": ("11111", "00100", "00100", "00100", "00100", "00100", "00100"),
    "U": ("10001", "10001", "10001", "10001", "10001", "10001", "01110"),
    "V": ("10001", "10001", "10001", "10001", "10001", "01010", "00100"),
    "W": ("10001", "10001", "10001", "10101", "10101", "11011", "10001"),
    "X": ("10001", "10001", "01010", "00100", "01010", "10001", "10001"),
    "Y": ("10001", "10001", "01010", "00100", "00100", "00100", "00100"),
    "Z": ("11111", "00001", "00010", "00100", "01000", "10000", "11111"),
    "0": ("01110", "10001", "10011", "10101", "11001", "10001", "01110"),
    "1": ("00100", "01100", "00100", "00100", "00100", "00100", "01110"),
    "2": ("01110", "10001", "00001", "00010", "00100", "01000", "11111"),
    "3": ("11111", "00010", "00100", "00010", "00001", "10001", "01110"),
    "4": ("00010", "00110", "01010", "10010", "11111", "00010", "00010"),
    "5": ("11111", "10000", "11110", "00001", "00001", "10001", "01110"),
    "6": ("00110", "01000", "10000", "11110", "10001", "10001", "01110"),
    "7": ("11111", "00001", "00010", "00100", "01000", "01000", "01000"),
    "8": ("01110", "10001", "10001", "01110", "10001", "10001", "01110"),
    "9": ("01110", "10001", "10001", "01111", "00001", "00010", "01100"),
    ".": ("00000", "00000", "00000", "00000", "00000", "01100", "01100"),
    ",": ("00000", "00000", "00000", "00000", "01100", "01100", "01000"),
    "'": ("01100", "01100", "01000", "00000", "00000", "00000", "00000"),
    "!": ("00100", "00100", "00100", "00100", "00100", "00000", "00100"),
    "?": ("01110", "10001", "00001", "00010", "00100", "00000", "00100"),
    ":": ("00000", "01100", "01100", "00000", "01100", "01100", "00000"),
    "-": ("00000", "00000", "00000", "11111", "00000", "00000", "00000"),
    "+": ("00000", "00100", "00100", "11111", "00100", "00100", "00000"),
    "/": ("00001", "00010", "00010", "00100", "01000", "01000", "10000"),
    "(": ("00010", "00100", "01000", "01000", "01000", "00100", "00010"),
    ")": ("01000", "00100", "00010", "00010", "00010", "00100", "01000"),
    "&": ("01100", "10010", "10100", "01000", "10101", "10010", "01101"),
    "#": ("01010", "01010", "11111", "01010", "11111", "01010", "01010"),
}

GLYPH_W = 5
GLYPH_H = 7
_UNKNOWN = ("11111", "10001", "10001", "10001", "10001", "10001", "11111")


def text_width(text, scale):
    """How wide this string will draw, in pixels, including the gaps."""
    if not text:
        return 0
    return (len(text) * (GLYPH_W + 1) - 1) * scale


def draw_text(canvas, text, x, y, scale, colour):
    """Blit a string onto an RGB array. Clipped, never raising."""
    height, width = canvas.shape[:2]
    colour = np.asarray(colour, dtype=np.uint8)
    cursor = x
    for char in str(text).upper():
        rows = _GLYPHS.get(char)
        if rows is None:
            rows = _UNKNOWN if not char.isspace() else _GLYPHS[" "]
        for row, bits in enumerate(rows):
            top = y + row * scale
            if top + scale <= 0 or top >= height:
                continue
            for col, bit in enumerate(bits):
                if bit != "1":
                    continue
                left = cursor + col * scale
                if left + scale <= 0 or left >= width:
                    continue
                canvas[max(0, top):top + scale,
                       max(0, left):left + scale] = colour
        cursor += (GLYPH_W + 1) * scale
    return cursor


def fit_scale(text, room, maximum, minimum=1):
    """The biggest scale this text fits in, down to `minimum`."""
    for scale in range(maximum, minimum - 1, -1):
        if text_width(text, scale) <= room:
            return scale
    return minimum


def shorten(text, room, scale):
    """Trim a string to what fits, with a full stop rather than a hard cut."""
    if text_width(text, scale) <= room:
        return text
    out = str(text)
    while out and text_width(out + "...", scale) > room:
        out = out[:-1]
    return (out + "...") if out else ""


# ---------------------------------------------------------------------------
# The sources
# ---------------------------------------------------------------------------

class PictureSource:
    """Something that can answer with a picture. Never raises."""

    kind = ""

    def frame(self, width, height):
        raise NotImplementedError

    def describe(self):
        return ""

    def start(self):
        return self

    def close(self):
        pass


class CardSource(PictureSource):
    """The station name, and what is playing, on a plain background.

    Redrawn only when something changes. A card is the same picture thirty
    times a second, and drawing it thirty times a second would be thirty times
    the work for no difference at all; the encoder is perfectly happy to be
    handed the same array again and squeezes it to almost nothing.
    """

    kind = C.PICTURE_CARD

    def __init__(self, name="", title="", background=None, foreground=None,
                 accent=None, clock=False):
        self.name = name or "TG Drop Deck"
        self._title = title or ""
        self.background = tuple(background or C.CARD_BACKGROUND)
        self.foreground = tuple(foreground or C.CARD_FOREGROUND)
        self.accent = tuple(accent or C.CARD_ACCENT)
        self.clock = bool(clock)
        self._lock = threading.Lock()
        self._cache = None
        self._cache_key = None
        self.redraws = 0

    # ------------------------------------------------------------ the title --
    @property
    def title(self):
        with self._lock:
            return self._title

    def set_title(self, title):
        """What is playing. Called from wherever the title changes."""
        with self._lock:
            self._title = title or ""

    def set_name(self, name):
        with self._lock:
            self.name = name or "TG Drop Deck"

    # ----------------------------------------------------------- the picture --
    def frame(self, width, height):
        minute = int(time.time() // 60) if self.clock else 0
        with self._lock:
            key = (width, height, self.name, self._title, minute)
            if key == self._cache_key and self._cache is not None:
                return self._cache
            canvas = self._draw(width, height, self.name, self._title)
            self._cache = canvas
            self._cache_key = key
            self.redraws += 1
            return canvas

    def _draw(self, width, height, name, title):
        drawn = self._draw_real(width, height, name, title)
        if drawn is not None:
            return drawn
        return self._draw_blocks(width, height, name, title)

    def _draw_real(self, width, height, name, title):
        """The card in a real typeface. None when Pillow is not here.

        Laid out from the same measurements as the blocky one so the card
        somebody has been broadcasting for months does not jump about: name
        centred above the middle, a rule under it, the title under that, and
        the clock in the top right corner.
        """
        try:
            from . import overlay
        except Exception:
            return None
        if not overlay.available():
            return None
        try:
            from PIL import Image, ImageDraw
        except Exception:
            return None
        try:
            card = Image.new("RGB", (width, height), tuple(self.background))
            pen = ImageDraw.Draw(card)
            margin = max(8, width // 16)
            room = width - margin * 2

            big = overlay.font(max(14, int(height * 0.115)), bold=True)
            small = overlay.font(max(11, int(height * 0.070)), bold=False)
            if big is None or small is None:
                return None

            shown = _shorten_real(pen, name, big, room)
            box = pen.textbbox((0, 0), shown, font=big)
            name_y = height // 2 - (box[3] - box[1])
            pen.text(((width - (box[2] - box[0])) // 2 - box[0], name_y),
                     shown, font=big, fill=tuple(self.foreground))

            # box[3], not box[3] - box[1]. textbbox is measured from the
            # drawing origin, so the INK ends at name_y + box[3]; using the
            # height instead put the rule through the middle of the name,
            # which is exactly where a descender lives.
            rule_y = name_y + box[3] + max(6, height // 50)
            rule_h = colours.even(height // 240)
            pen.rectangle([margin, rule_y, width - margin, rule_y + rule_h],
                          fill=tuple(self.accent))

            if title:
                shown = _shorten_real(pen, title, small, room)
                tbox = pen.textbbox((0, 0), shown, font=small)
                pen.text(((width - (tbox[2] - tbox[0])) // 2 - tbox[0],
                          rule_y + rule_h + max(8, height // 40)),
                         shown, font=small, fill=tuple(self.accent))

            if self.clock:
                stamp = time.strftime("%H:%M")
                cbox = pen.textbbox((0, 0), stamp, font=small)
                pen.text((width - margin - (cbox[2] - cbox[0]) - cbox[0],
                          margin), stamp, font=small, fill=tuple(self.accent))
            # np.array, NOT np.asarray. asarray on a PIL image hands back
            # a READ ONLY view, and the overlay then raised on every single
            # frame into a swallowed except, so a card has never carried the
            # words since Pillow started being bundled in 3.5.0. `draw_on`
            # copies now as well, so this is belt and braces on purpose:
            # anything else that reaches for a frame and writes it would hit
            # the same wall and say nothing.
            return np.array(card, dtype=np.uint8)
        except Exception:
            # Anything at all goes wrong and the blocky card still works.
            return None

    def _draw_blocks(self, width, height, name, title):
        canvas = solid(height, width, self.background)

        margin = max(8, width // 16)
        room = width - margin * 2

        # The station name, as big as it will go.
        name_scale = fit_scale(name, room, max(1, height // 90))
        name_text = shorten(name, room, name_scale)
        name_y = height // 2 - GLYPH_H * name_scale
        draw_text(canvas, name_text,
                  (width - text_width(name_text, name_scale)) // 2,
                  name_y, name_scale, self.foreground)

        # A rule under it, which is the whole of the decoration.
        rule_y = name_y + GLYPH_H * name_scale + max(4, height // 60)
        rule_h = colours.even(height // 240)
        canvas[rule_y:rule_y + rule_h,
               margin:width - margin] = np.asarray(self.accent, dtype=np.uint8)

        # And what is playing, under that.
        if title:
            title_scale = fit_scale(title, room, max(1, name_scale - 1))
            title_text = shorten(title, room, title_scale)
            draw_text(canvas, title_text,
                      (width - text_width(title_text, title_scale)) // 2,
                      rule_y + rule_h + max(6, height // 40),
                      title_scale, self.accent)

        if self.clock:
            stamp = time.strftime("%H:%M")
            scale = max(1, height // 180)
            draw_text(canvas, stamp,
                      width - margin - text_width(stamp, scale),
                      margin, scale, self.accent)
        return canvas

    def describe(self):
        return "a card"


class ImageSource(PictureSource):
    """The user's own artwork, scaled once and kept.

    Read through PyAV, which is already here, so a PNG or a JPEG both work
    without another imaging library going into the build.
    """

    kind = C.PICTURE_IMAGE

    def __init__(self, path, background=None):
        self.path = path
        self.background = tuple(background or C.CARD_BACKGROUND)
        self.error = ""
        self._cache = None
        self._cache_size = None
        self._source = None

    def _load(self):
        if self._source is not None or self.error:
            return
        if not self.path or not os.path.isfile(self.path):
            self.error = "that picture file is not there"
            return
        if av is None:
            self.error = "this copy cannot read pictures"
            return
        try:
            with av.open(self.path) as container:
                for frame in container.decode(video=0):
                    self._source = frame.to_ndarray(format="rgb24")
                    break
        except Exception:
            self.error = "that file is not a picture this can read"

    def frame(self, width, height):
        if self._cache_size == (width, height) and self._cache is not None:
            return self._cache
        self._load()
        canvas = solid(height, width, self.background)
        if self._source is not None:
            canvas = _letterbox(self._source, canvas)
        self._cache = canvas
        self._cache_size = (width, height)
        return canvas

    def describe(self):
        if self.error:
            return "a picture that could not be read"
        return "a picture"


def solid(height, width, colour):
    """A picture of one colour, made the fast way.

    `canvas[:, :] = (r, g, b)` reads as the obvious fill and is the slowest
    way numpy has to do it: the innermost run is three bytes long, so it
    steps a pixel at a time. Measured 30 November 2026 at 1280x720: 11.5 ms
    that way, 1.0 ms filling one row and copying the row down, the same
    bytes. The screen paid the slow one for every frame on the thread
    carrying the sound, and under a game's load it was 23 ms of a 33 ms
    frame. Tony's stream crackled.
    """
    row = np.empty((int(width), 3), dtype=np.uint8)
    row[:] = np.asarray(colour, dtype=np.uint8)
    canvas = np.empty((int(height), int(width), 3), dtype=np.uint8)
    canvas[:] = row
    return canvas


def paint(region, colour):
    """Fill part of a picture with one colour, the fast way. See solid()."""
    if region.ndim != 3 or not region.shape[0] or not region.shape[1]:
        return region
    row = np.empty((region.shape[1], 3), dtype=np.uint8)
    row[:] = np.asarray(colour, dtype=np.uint8)
    region[:] = row
    return region


def _letterbox(source, canvas):
    """Fit `source` inside `canvas` without stretching it out of shape."""
    height, width = canvas.shape[:2]
    src_h, src_w = source.shape[:2]
    if not src_h or not src_w:
        return canvas
    scale = min(width / float(src_w), height / float(src_h))
    new_w = max(1, int(src_w * scale))
    new_h = max(1, int(src_h * scale))
    top = (height - new_h) // 2
    left = (width - new_w) // 2
    # THE COMMON CASE IS NO RESIZE AT ALL, and it used to pay for one anyway.
    # `ScreenSource._run` already StretchBlts to the destination size on the
    # GDI side, so on a 16:9 screen the picture arriving here is exactly the
    # size of the canvas. Measured 12 September 2026 at 1280x720: building
    # the two index arrays and doing two fancy index gathers to move the data
    # unchanged cost **41.28 ms median, p95 49.74 ms**, against a whole frame
    # budget of 33.33 ms, and it is called inline on the thread carrying the
    # audio. The same data move as a slice assignment is 1.12 ms.
    #
    # That was the whole of SplitSource.frame costing 31.28 ms median and up
    # to 60.27 ms at 720p.
    if new_w == src_w and new_h == src_h:
        canvas[top:top + new_h, left:left + new_w] = source
        return canvas
    # Nearest neighbour, by indexing. It is a still picture on a video stream
    # and this avoids another dependency for something nobody will see.
    rows = (np.arange(new_h) * (src_h / float(new_h))).astype(np.int32)
    cols = (np.arange(new_w) * (src_w / float(new_w))).astype(np.int32)
    scaled = source[np.clip(rows, 0, src_h - 1)][:, np.clip(cols, 0, src_w - 1)]
    canvas[top:top + new_h, left:left + new_w] = scaled
    return canvas


class FallbackSource(PictureSource):
    """One source, with another behind it when the first cannot answer.

    This is what makes a camera safe to use on a live show. A camera that is
    unplugged, or taken by another program halfway through, falls back to the
    card and the show carries on. Coming off air because a webcam was pulled
    out is the failure this exists to prevent.
    """

    def __init__(self, primary, backup, on_fallback=None):
        self.primary = primary
        self.backup = backup
        self.on_fallback = on_fallback or (lambda reason: None)
        self.fallen_back = False
        self.reason = ""
        self._tried_at = 0.0
        #: When this was FIRST asked for a picture. A source that has not
        #: answered yet is starting, not broken, and the difference is the
        #: whole of `_starting` below.
        self._first_asked = 0.0
        #: Whether the card is standing in only while the real one starts.
        #: Not the same as `fallen_back`: nothing is announced, nothing is
        #: latched, and the next frame asks the primary again.
        self.starting = False

    @property
    def kind(self):
        return self.primary.kind

    def start(self):
        try:
            self.primary.start()
        except Exception as exc:
            self._fall_back(str(exc))
        self.backup.start()
        return self

    def wait_ready(self, timeout=None):
        """Wait for the real source, not the card standing in for it.

        Delegated to the primary, because the backup is a card and a card is
        ready the moment it exists. Without this a preview of a camera
        photographs the card: opening a webcam is 0.58 seconds and the first
        frame() call lands long before that.
        """
        waiter = getattr(self.primary, "wait_ready", None)
        if waiter is None:
            return True
        try:
            return bool(waiter(timeout))
        except Exception:
            return False

    def frame(self, width, height):
        """The primary if it can answer, otherwise the backup.

        It RETRIES. The first version gave up for good on the first failure,
        and its recovery branch sat inside `if not self.fallen_back` where it
        could never run. One glitched frame, or OBS holding the camera for a
        moment, meant the card for the rest of a three hour show even after
        the camera was fine again. Retrying costs one call every few seconds
        and gets the presenter their camera back.
        """
        now = time.monotonic()
        if self.fallen_back and (now - self._tried_at) >= C.PICTURE_RETRY_SECONDS:
            self._tried_at = now
            # START IT AGAIN FIRST. Measured: a camera unplugged, taken by
            # another program, or reset by its driver leaves its reader
            # thread EXITED, and asking a dead source for another frame
            # answers None for ever. So "the camera is back" was unreachable
            # for every fault except a stall with the thread still alive,
            # which is the narrowest of the cases this retry exists for.
            # CameraSource.start and ScreenSource.start clear their own
            # thread on the way out now, so calling start on a live one is
            # the no op it always was.
            try:
                self.primary.start()
            except Exception:
                pass
            picture = self._ask(width, height)
            if picture is not None:
                self.fallen_back = False
                self.reason = ""
                try:
                    self.on_fallback("The camera is back")
                except Exception:
                    pass
                return picture
        elif not self.fallen_back:
            picture = self._ask(width, height)
            if picture is not None:
                self.starting = False
                return picture
            if self._starting():
                # STAND IN, do not fall back. No latch, no announcement, and
                # the very next frame asks the primary again, so a camera
                # appears the moment it is ready rather than five seconds
                # later. Measured: this was five of the first eight seconds
                # of a split screen recording, and an announcement saying
                # the picture had stopped when it had not started.
                self.starting = True
                return self.backup.frame(width, height)
            self.starting = False
            self._fall_back(getattr(self.primary, "error", "")
                            or "the picture stopped")
        return self.backup.frame(width, height)

    def _starting(self):
        """Has the primary simply not produced its first frame yet.

        Three ways out of it, and each one matters. A source that has said
        what is wrong is BROKEN, not starting, so a camera another program
        holds is reported at once rather than three seconds later. A source
        that has ever answered has started, so this can never excuse a
        picture that dies later. And there is a ceiling, because a source
        that goes quiet without setting an error would otherwise be excused
        for ever.
        """
        started = getattr(self.primary, "frames_read", None)
        if started is None:
            # It cannot say whether it has ever produced anything, so None is
            # taken at face value. The grace is opt in, claimed only by a
            # source that counts its own frames: CameraSource, ScreenSource
            # and SplitSource all do. Anything else keeps the old behaviour,
            # which is what the checks in tests/test_video.py describe.
            return False
        if started:
            # It has answered before, so this is a source that has STOPPED,
            # which is the case the fallback exists for. Never excused.
            return False
        if getattr(self.primary, "error", ""):
            return False
        now = time.monotonic()
        if not self._first_asked:
            self._first_asked = now
        return (now - self._first_asked) < C.PICTURE_START_SECONDS

    def _ask(self, width, height):
        try:
            return self.primary.frame(width, height)
        except Exception as exc:
            if not self.fallen_back:
                self.reason = str(exc)
            return None

    def _fall_back(self, reason):
        if self.fallen_back:
            return
        self.fallen_back = True
        self.reason = reason
        # Said once, not once a frame. A camera that has gone is going to keep
        # being gone thirty times a second.
        try:
            self.on_fallback(reason)
        except Exception:
            pass

    def describe(self):
        if self.fallen_back:
            return "%s, showing a card instead" % self.primary.describe()
        if self.starting:
            # Said as what it is. "Showing a card instead" about a camera
            # that is opening reads as a fault and is not one. The sources
            # say "still starting" themselves, so this does not repeat it:
            # "a camera that is still starting, starting up" was the first
            # attempt and it is the sort of sentence nobody would write by
            # hand.
            said = self.primary.describe()
            if "starting" in said.lower():
                return said
            return "%s, starting up" % said
        return self.primary.describe()

    def set_title(self, title):
        for source in (self.primary, self.backup):
            setter = getattr(source, "set_title", None)
            if setter is not None:
                setter(title)

    def close(self):
        for source in (self.primary, self.backup):
            try:
                source.close()
            except Exception:
                pass


def _shorten_real(pen, text, face, room):
    """The text, with an ellipsis when it will not fit. Real glyph widths."""
    if pen.textlength(text, font=face) <= room:
        return text
    cut = text
    while cut and pen.textlength(cut + "...", font=face) > room:
        cut = cut[:-1]
    return (cut + "...") if cut else "..."


def brand(settings):
    """The three brand colours out of a settings dict, as RGB triples.

    One place, so the card, the letterbox bars, the overlay and the split's
    edge cannot drift apart. Names in, numbers out: the user only ever sees
    the names, and colours.py explains why.
    """
    from . import colours
    return (colours.rgb(settings.get("colour_background")
                        or C.COLOUR_BACKGROUND),
            colours.rgb(settings.get("colour_text") or C.COLOUR_TEXT),
            colours.rgb(settings.get("colour_accent") or C.COLOUR_ACCENT))


def build(settings, on_fallback=None):
    """The picture source one station's settings ask for.

    A camera and a picture file both get the card behind them, because a
    camera that is unplugged or a file that has been moved must not be the end
    of a broadcast. The card alone needs no such thing: it cannot fail.
    """
    back, ink, accent = brand(settings)
    card = CardSource(name=settings.get("name") or settings.get("stream_name")
                      or "TG Drop Deck",
                      title=settings.get("title", ""),
                      clock=bool(settings.get("picture_clock", False)),
                      background=back, foreground=ink, accent=accent)
    kind = settings.get("picture", C.PICTURE_CARD)
    width = settings.get("video_width")
    height = settings.get("video_height")
    fps = settings.get("video_fps")
    if kind == C.PICTURE_IMAGE:
        primary = ImageSource(settings.get("picture_file", ""), background=back)
    elif kind == C.PICTURE_CAMERA:
        primary = _camera(settings, width, height, fps)
    elif kind == C.PICTURE_SCREEN:
        primary = _screen(settings, width, height, fps)
    elif kind == C.PICTURE_SPLIT:
        # Imported here for the same reason as the other two, and the camera
        # is built even when it cannot open: SplitSource reports that itself
        # and goes on with the screen, which is still a show.
        from .screen import SplitSource
        primary = SplitSource(_screen(settings, width, height, fps),
                              _camera(settings, width, height, fps),
                              edge=accent,
                              corner=settings.get("split_corner"))
    else:
        return card
    return FallbackSource(primary, card, on_fallback)


def _camera(settings, width, height, fps):
    # Imported here rather than at the top: picture.py is what camera.py
    # imports, and the other way round as well would be a cycle.
    from .camera import CameraSource
    return CameraSource(settings.get("camera", ""), width, height, fps,
                        bars=brand(settings)[0])


def _screen(settings, width, height, fps):
    from .screen import ScreenSource
    return ScreenSource(settings.get("screen", "") or C.SCREEN_ALL,
                        width, height, fps, bars=brand(settings)[0])
