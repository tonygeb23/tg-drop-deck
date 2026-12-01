"""4.0.1: a game on air no longer makes the stream crackle.

Tony, 30 November 2026: "I did a stream on youtube. it was great with Drop
Deck until I added Hearthstone as an audio source and showed it on screen,
audio got super crackly there on out."

Measured with tools/check_game_load.py on his laptop, with Hearthstone open
and on screen: under a game's load every picture took longer than the sound
it was paid for, the stream's bus filled, and from then on it threw audio
away every ten milliseconds. Four fixes, each checked here with no sound
card, no camera and nothing leaving the machine:

* a background fill that cost 8 to 23 ms a frame (`picture.solid`), and the
  screen not filling at all when the capture is the frame;
* one colour converter per broadcast instead of one per frame;
* pictures give way to the sound while show is waiting, with keyframes kept
  by the clock;
* a full bus cuts once instead of splicing every write; the process goes up
  one step while live.
"""
import os
import sys
import time

import numpy as np

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "tools"))

import tempfile as _tempfile                       # noqa: E402
os.environ["APPDATA"] = _tempfile.mkdtemp(prefix="dropdeck-401-")

from dropdeck import constants as C                # noqa: E402
from dropdeck import picture, priority, screen     # noqa: E402
from dropdeck.audiofile import CHANNELS            # noqa: E402
from dropdeck.streamout import AirBus, RtmpDestination  # noqa: E402

RATE = 48000
passed = failed = 0


def check(name, condition, detail=""):
    global passed, failed
    if condition:
        passed += 1
        print("  ok   %s" % name)
    else:
        failed += 1
        print("  FAIL %s %s" % (name, detail))


def tone(frames, start=0, freq=440.0):
    t = (np.arange(frames) + start) / float(RATE)
    wave = (0.2 * np.sin(2 * np.pi * freq * t)).astype(np.float32)
    return np.repeat(wave[:, None], CHANNELS, axis=1)


# ---------------------------------------------------------------------------
print("The fast fill is the same picture as the slow one")
# ---------------------------------------------------------------------------
colour = (26, 35, 126)
slow = np.empty((720, 1280, 3), dtype=np.uint8)
slow[:, :] = np.asarray(colour, dtype=np.uint8)
fast = picture.solid(720, 1280, colour)
check("solid() gives exactly the bytes of the old fill",
      fast.shape == slow.shape and np.array_equal(fast, slow))
check("and is writable, so a caller may draw on it", fast.flags.writeable)

took = []
for _ in range(20):
    began = time.perf_counter()
    picture.solid(720, 1280, colour)
    took.append(time.perf_counter() - began)
old = []
for _ in range(5):
    began = time.perf_counter()
    slow[:, :] = np.asarray(colour, dtype=np.uint8)
    old.append(time.perf_counter() - began)
check("and is several times quicker at 720p",
      np.median(took) * 3 < np.median(old),
      "%.2f ms against %.2f ms" % (np.median(took) * 1000,
                                   np.median(old) * 1000))

canvas = np.zeros((360, 640, 3), dtype=np.uint8)
picture.paint(canvas[10:50, 600:640], (200, 10, 20))
check("paint() fills only the region it is given",
      (canvas[10:50, 600:640] == (200, 10, 20)).all()
      and not canvas[:10].any() and not canvas[50:].any()
      and not canvas[:, :600].any())
picture.paint(canvas[0:0, 0:10], (1, 2, 3))
check("and an empty region is not an error", True)


# ---------------------------------------------------------------------------
print("\nThe screen hands over its capture without repainting it")
# ---------------------------------------------------------------------------
class _Screen(screen.ScreenSource):
    """A ScreenSource with a capture put in by hand. No desktop is read."""

    def __init__(self, capture, bars=(1, 2, 3)):
        super().__init__(C.SCREEN_ALL, 1280, 720, 30, bars=bars)
        self._latest = capture
        self._latest_at = time.monotonic()


grab = np.random.default_rng(3).integers(0, 255, (720, 1280, 3),
                                         dtype=np.uint8)
src = _Screen(grab)
out = src.frame(1280, 720)
check("a capture the size of the frame IS the frame, no fill, no copy",
      out is grab)
check("and asking again hands back the same, cached",
      src.frame(1280, 720) is grab)

narrow = np.full((720, 960, 3), 200, dtype=np.uint8)
src = _Screen(narrow, bars=(9, 8, 7))
out = src.frame(1280, 720)
check("a capture that does not fill the frame still gets the bars",
      out.shape == (720, 1280, 3)
      and (out[:, :100] == (9, 8, 7)).all()
      and (out[:, 160:1120] == 200).all())
check("and the capture itself is not written into", (narrow == 200).all())


class _Camera:
    frames_read = 1

    def __init__(self):
        self.picture = np.full((720, 1280, 3), 50, dtype=np.uint8)

    def frame(self, width, height):
        return picture._letterbox(self.picture,
                                  picture.solid(height, width, (0, 0, 0)))


split = screen.SplitSource(_Screen(grab), _Camera(), edge=(10, 200, 30),
                           corner="top right")
kept = grab.copy()
out = split.frame(1280, 720)
check("the split draws the camera on a copy of the screen's capture",
      out is not grab)
check("and the capture itself is unchanged after the split drew on it",
      np.array_equal(grab, kept))
box_w = int(round(1280 * C.SPLIT_INSET_WIDTH))
margin = int(round(1280 * C.SPLIT_INSET_MARGIN))
left = 1280 - box_w - margin
check("the inset border is painted in the accent colour",
      tuple(out[int(round(720 * C.SPLIT_INSET_MARGIN)) - 1, left + 5])
      == (10, 200, 30), tuple(out[int(round(720 * C.SPLIT_INSET_MARGIN)) - 1,
                                  left + 5]))


# ---------------------------------------------------------------------------
print("\nThe bus cuts once when it is full, instead of a splice every write")
# ---------------------------------------------------------------------------
bus = AirBus(RATE, seconds=1.0, cut=True)
written = 0
while written < RATE * 1.5:
    bus.write("card", tone(480, written))
    written += 480
check("a full bus with cut threw half of itself away, once",
      bus.cuts == 1 and bus.dropped == 1, (bus.cuts, bus.dropped))
check("and is not full afterwards, so later writes are not spliced",
      bus.available() < bus.frames, bus.available())
first = bus.read(480)
check("the first read after the cut comes up from silence",
      abs(float(first[0, 0])) < 1e-6
      and float(np.abs(first[240:]).max()) > 0.1)
second = bus.read(480)
check("and the read after that is untouched", float(np.abs(second).max()) > 0.1)

old_way = AirBus(RATE, seconds=1.0)
written = 0
while written < RATE * 1.5:
    old_way.write("card", tone(480, written))
    written += 480
check("without cut a full bus still overwrites write by write, as before "
      "(the send and the monitor keep that)",
      old_way.cuts == 0 and old_way.dropped >= 50
      and old_way.available() == old_way.frames, old_way.dropped)


# ---------------------------------------------------------------------------
print("\nPictures give way to the sound, and keyframes keep to the clock")
# ---------------------------------------------------------------------------
from mock_rtmp import MockRTMP                     # noqa: E402


class Moving(picture.PictureSource):
    """A picture that changes every frame, so the encoder has real work."""

    def __init__(self):
        self.n = 0
        self.base = np.random.default_rng(5).integers(
            0, 255, (360, 640, 3), dtype=np.uint8)

    def frame(self, width, height):
        self.n += 1
        return np.roll(self.base, self.n * 5, axis=1)

    def describe(self):
        return "moving"

    def close(self):
        pass


SECONDS = 8
with MockRTMP.spawn(seconds=40) as server:
    dest = RtmpDestination(
        {"server": "rtmp", "host": server.url.rsplit("/", 1)[0],
         "password": server.url.rsplit("/", 1)[1], "bitrate": 128,
         "video_width": 640, "video_height": 360, "video_fps": 30,
         "video_bitrate": 1200},
        RATE, video_source=Moving())
    dest.connect()
    block = int(RATE / 30)
    sent = 0
    while sent < RATE * SECONDS:
        # Behind for the middle four seconds, as a busy machine would be.
        at = sent / float(RATE)
        dest.behind = 0.5 if 2.0 <= at < 6.0 else 0.0
        dest.feed(tone(block, sent))
        sent += block
    shed = dest.pictures_shed
    clock = dest._frames_sent
    dest.close()

result = server.result()
check("pictures were left out while the show was behind",
      shed > 60, shed)
check("and none outside it: the picture clock still reached the end",
      clock >= SECONDS * 30 - 2, clock)
check("the sound all arrived", result.audio > SECONDS * 40, result.audio)
stamps = result.video_timestamps
gaps = np.diff(stamps) if len(stamps) > 1 else np.array([0])
check("a picture still went at least every %.1f s while shedding"
      % C.RTMP_SHED_KEEP_SECONDS,
      len(gaps) and gaps.max() <= C.RTMP_SHED_KEEP_SECONDS * 1000 + 40,
      gaps.max() if len(gaps) else None)
check("and at the full rate either side of it",
      int((np.asarray(stamps) < 2000).sum()) >= 55,
      int((np.asarray(stamps) < 2000).sum()))

opened = result.container()
keys = []
for packet in opened.demux(opened.streams.video[0]):
    if packet.is_keyframe and packet.pts is not None:
        keys.append(float(packet.pts * packet.time_base))
opened.close()
key_gaps = np.diff(keys) if len(keys) > 1 else np.array([99.0])
check("keyframes never more than %d s apart, shedding or not"
      % C.RTMP_KEYFRAME_SECONDS,
      len(keys) >= 3 and key_gaps.max() <= C.RTMP_KEYFRAME_SECONDS + 0.1,
      ["%.2f" % k for k in keys])

decoded = 0
opened = result.container()
for _frame in opened.decode(video=0):
    decoded += 1
opened.close()
# The server counts every video tag, and two of them are not pictures: the
# H.264 sequence header first and the end of sequence marker last.
check("every picture that went decodes", decoded == result.video - 2,
      (decoded, result.video))


# ---------------------------------------------------------------------------
print("\nA picture recording puts the sound first the same way")
# ---------------------------------------------------------------------------
from dropdeck import videorecord                   # noqa: E402


class _Bus:
    samplerate = RATE

    def __init__(self):
        self.waiting = 0

    def available(self):
        return self.waiting


rbus = _Bus()
rec = videorecord.VideoRecorder(rbus, None, width=640, height=360, fps=30)
rec._video = object()                      # anything that is not None
emitted = []
rec._emit_one = lambda: (emitted.append(rec.frames_sent),
                         setattr(rec, "frames_sent", rec.frames_sent + 1))
step = int(RATE / 30)
for n in range(1, 301):                    # ten seconds of pictures
    rec.frames_written = n * step
    rbus.waiting = int(RATE * 0.5) if 90 <= n < 210 else 0
    rec._pump_video()
behind = [f for f in emitted if 95 <= f < 205]
check("pictures were skipped while sound was waiting",
      rec.dropped_pictures > 60, rec.dropped_pictures)
check("but one still went at least twice a second",
      len(behind) >= 7 and max(np.diff(behind)) <= 16,
      behind)
check("and every picture went outside the busy stretch",
      sum(1 for f in emitted if f < 85) >= 80, len(emitted))
check("the picture clock kept up with the sound throughout",
      abs(rec.frames_sent - int(rec.audio_seconds * 30)) <= 5,
      (rec.frames_sent, rec.audio_seconds))


# ---------------------------------------------------------------------------
print("\nThe converter is kept, and the colours are still BT.709")
# ---------------------------------------------------------------------------
import av                                          # noqa: E402

with MockRTMP.spawn(seconds=40) as server:
    flat = picture.CardSource(name="x")
    dest = RtmpDestination(
        {"server": "rtmp", "host": server.url.rsplit("/", 1)[0],
         "password": server.url.rsplit("/", 1)[1], "bitrate": 128,
         "video_width": 640, "video_height": 360, "video_fps": 30,
         "video_bitrate": 1200},
        RATE, video_source=None)
    dest.connect()
    first_converter = None
    for colour_name, rgb in (("white", (255, 255, 255)), ("red", (255, 0, 0)),
                             ("blue", (0, 0, 255))):
        class Flat(picture.PictureSource):
            def frame(self, width, height, rgb=rgb):
                return picture.solid(height, width, rgb)

            def describe(self):
                return "flat"
        dest.set_video_source(Flat())
        for _ in range(15):
            dest.feed(tone(int(RATE / 30)))
        if first_converter is None:
            first_converter = dest._reformatter
    same = dest._reformatter is first_converter and first_converter is not None
    dest.close()
check("one converter served the whole broadcast", same)
result = server.result()
opened = result.container()
ys = []
for frame in opened.decode(video=0):
    ys.append(int(np.median(frame.to_ndarray(format="yuv420p")[:360])))
opened.close()
check("white, red and blue land on 235, 63 and 32",
      any(abs(y - 235) <= 2 for y in ys) and any(abs(y - 63) <= 2 for y in ys)
      and any(abs(y - 32) <= 2 for y in ys), sorted(set(ys)))


# ---------------------------------------------------------------------------
print("\nThe process goes up one step while live, and only from normal")
# ---------------------------------------------------------------------------
before = priority.current_class()
check("this test starts at normal", before == priority.NORMAL_PRIORITY_CLASS,
      hex(before))
check("live raises it to above normal",
      priority.for_live_show(True)
      and priority.current_class() == priority.ABOVE_NORMAL_PRIORITY_CLASS)
check("asking again changes nothing", priority.for_live_show(True))
check("off air puts it back",
      not priority.for_live_show(False)
      and priority.current_class() == priority.NORMAL_PRIORITY_CLASS)

BELOW = 0x00004000
priority._set_class(BELOW)
priority.for_live_show(True)
check("a priority somebody chose themselves is left alone",
      priority.current_class() == BELOW and not priority.raised(),
      hex(priority.current_class()))
priority.for_live_show(False)
check("and is still theirs afterwards", priority.current_class() == BELOW)
priority._set_class(priority.NORMAL_PRIORITY_CLASS)

priority.for_live_show(True)
priority._set_class(priority.NORMAL_PRIORITY_CLASS)   # changed in Task Manager
priority._set_class(0x00000080)                        # to high, say
priority.for_live_show(False)
check("a change made while live is not undone on the way off air",
      priority.current_class() == 0x00000080, hex(priority.current_class()))
priority._set_class(priority.NORMAL_PRIORITY_CLASS)

handle = priority.audio_thread()
check("a thread can ask for the Pro Audio class", handle is not None)
priority.release_audio_thread(handle)
priority.release_audio_thread(None)
check("and giving it back, or nothing, never raises", True)

priority.for_live_show(True)
check("live holds Windows' timer at one millisecond", priority.fine_timer())
priority.for_live_show(True)
priority.for_live_show(False)
check("and gives it back once off air, however often live was asked",
      not priority.fine_timer())
priority._set_class(BELOW)
priority.for_live_show(True)
check("the timer is held even when the priority is somebody else's",
      priority.fine_timer() and not priority.raised())
priority.for_live_show(False)
check("and given back", not priority.fine_timer())
priority._set_class(priority.NORMAL_PRIORITY_CLASS)


# ---------------------------------------------------------------------------
print("\nA program's ring keeps a program's margin, a microphone's its own")
# ---------------------------------------------------------------------------
from dropdeck import proccapture                   # noqa: E402
from dropdeck.micinput import MicInput, _Ring       # noqa: E402

cap = proccapture.ProcessCapture(samplerate=RATE)
check("a program capture's rings keep %d ms"
      % (C.PROGRAM_RING_MARGIN_SECONDS * 1000),
      cap._air.margin_seconds == C.PROGRAM_RING_MARGIN_SECONDS
      and cap._monitor.margin_seconds == C.PROGRAM_RING_MARGIN_SECONDS)
mic = MicInput(duck_bus=None, samplerate=RATE)
check("a microphone's still keep %d ms, its delay in the presenter's ears"
      % (C.RING_MARGIN_SECONDS * 1000),
      mic._air.margin_seconds == C.RING_MARGIN_SECONDS
      and mic._monitor.margin_seconds == C.RING_MARGIN_SECONDS)


def jittery(margin, seed=7, seconds=120):
    """A writer on 10 ms packets, one in fifty of them 12 to 25 ms late."""
    ring = _Ring(rate=RATE, margin=margin)
    rng = np.random.default_rng(seed)
    t_write = 0.0
    t_read = 0.0
    written = 0
    while t_read < seconds:
        late = rng.uniform(0.012, 0.025) if rng.random() < 0.02 else 0.0
        next_write = written * 0.010 + late
        while t_read + 0.010 <= next_write:
            ring.read(480)
            t_read += 0.010
        ring.write(tone(480, written * 480))
        written += 1
    return ring


narrow = jittery(C.RING_MARGIN_SECONDS)
wide = jittery(C.PROGRAM_RING_MARGIN_SECONDS)
check("with a late writer now and again, the program margin splices far less",
      (wide.holes + wide.rescues + wide.inserts)
      < (narrow.holes + narrow.rescues + narrow.inserts),
      "5 ms: %d holes %d rescues %d repeats; 30 ms: %d, %d, %d"
      % (narrow.holes, narrow.rescues, narrow.inserts,
         wide.holes, wide.rescues, wide.inserts))
check("and makes no holes at all", wide.holes == 0, wide.holes)


# ---------------------------------------------------------------------------
print("\nBehind is blamed on the right thing, and pictures are mentioned once")
# ---------------------------------------------------------------------------
from dropdeck.streamout import Streamer           # noqa: E402

said = []
streamer = Streamer(AirBus(RATE), {"server": "rtmp"}, on_trouble=said.append)


class _Dest:
    def __init__(self):
        self.work_seconds = 0.0
        self.mux_seconds = 0.0
        self.pictures_shed = 0


busy_dest = _Dest()
streamer._worry_from = (0.0, 0.0)
busy_dest.work_seconds, busy_dest.mux_seconds = 10.0, 1.0
line = streamer._behind_sentence(busy_dest, 3.0)
check("mostly encoding: the computer is named, not the connection",
      "computer" in line and "bitrate" not in line, line)
slow_dest = _Dest()
slow_dest.work_seconds, slow_dest.mux_seconds = 10.0, 8.0
line = streamer._behind_sentence(slow_dest, 3.0)
check("mostly waiting on the network: the connection and the bitrate",
      "connection" in line and "bitrate" in line, line)

streamer._destination = busy_dest
busy_dest.pictures_shed = 10
streamer._watch_backlog()
check("a moment's hiccup says nothing", not said, said)
busy_dest.pictures_shed = C.RTMP_BUSY_SAY_PICTURES
streamer._watch_backlog()
streamer._watch_backlog()
check("three seconds of pictures given way is said, once",
      len(said) == 1 and "fewer pictures" in said[0]
      and "sound" in said[0], said)
streamer._destination = None

# Losing audio is said per episode, not once a session.
said.clear()
lossy = Streamer(AirBus(RATE), {"server": "rtmp"}, on_trouble=said.append)
lossy.bus.dropped = 3
lossy._watch_backlog()
lossy.bus.dropped = 9
lossy._watch_backlog()
check("a run of drops is one sentence", said.count(
    "The stream is losing audio. Listeners are hearing gaps") == 1, said)
lossy._dropped_told_at -= C.STREAM_BEHIND_AGAIN + 1     # a quiet minute
lossy.bus.dropped = 12
lossy._watch_backlog()
check("drops starting again after a quiet minute are said again",
      said.count("The stream is losing audio. Listeners are hearing gaps")
      == 2, said)


# ---------------------------------------------------------------------------
print("\nThe screen is grabbed by what is in view")
# ---------------------------------------------------------------------------
now = 100.0
check("moving: grabbed at the stream's rate",
      abs(screen.pace(None, now, 30) - 1 / 30.0) < 1e-9)
check("still for less than %.0f s: still the stream's rate"
      % C.SCREEN_STILL_AFTER,
      abs(screen.pace(now - C.SCREEN_STILL_AFTER / 2, now, 30) - 1 / 30.0)
      < 1e-9)
check("still for longer: %d grabs a second" % C.SCREEN_STILL_FPS,
      abs(screen.pace(now - C.SCREEN_STILL_AFTER - 0.1, now, 30)
          - 1.0 / C.SCREEN_STILL_FPS) < 1e-9)
check("never slower than the stream asked for, at a low frame rate",
      abs(screen.pace(now - 5, now, 5) - 1 / 5.0) < 1e-9)
grid = np.full((45, 80, 3), 100, dtype=np.uint8)
caret = grid.copy()
caret[20, 40] = 255                    # one cell, a caret or a clock digit
moved = np.roll(np.random.default_rng(2).integers(0, 255, (45, 80, 3),
                                                  dtype=np.uint8), 3, axis=1)
check("a blinking caret counts as still",
      screen.change(grid, caret) < C.SCREEN_STILL_LEVELS,
      screen.change(grid, caret))
check("a moving picture counts as moving",
      screen.change(grid, moved) > C.SCREEN_STILL_LEVELS,
      screen.change(grid, moved))
check("a change of size counts as moving",
      screen.change(grid, grid[:40]) > C.SCREEN_STILL_LEVELS)

priority.disable_for_tests()
check("switched off for a measurement, it does nothing",
      not priority.for_live_show(True)
      and priority.current_class() == priority.NORMAL_PRIORITY_CLASS
      and priority.audio_thread() is None)

print("\n%d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
