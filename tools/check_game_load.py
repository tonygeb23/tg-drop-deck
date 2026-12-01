"""Does a game on air make the show crackle.

Tony, 30 November 2026: "I did a stream on youtube. it was great with Drop
Deck until I added Hearthstone as an audio source and showed it on screen,
audio got super crackly there on out."

Every other check here runs one piece at a time, on an idle machine. This
runs the pieces a live show runs, together, at real time, while a game is
running: program captures of real programs (the game among them), the mixer
called on a sound card's deadline from a thread at the priority Windows
gives a sound card, the real screen capture, and the real video encoder
publishing to `tools/mock_rtmp.py`. Then it counts the things a listener
hears as crackle:

  * holes and repeats in each program's ring (micinput._Ring), which is
    where a capture thread that was kept off the processor turns into a
    click on air;
  * how late the sound card's callback ran, which is a click in the room;
  * audio the air bus had to throw away, which is a gap on the stream.

    python tools/check_game_load.py [seconds] [--programs a.exe,b.exe]
                                    [--load N] [--encoder NAME]
                                    [--picture screen|card] [--before]

`--load N` adds N busy processes at normal priority, standing in for a game
in the middle of a match. `--before` turns this release's protections off
(process priority, capture thread priority, the switch interval, the program
ring's margin), so the same run can be measured both ways.

Silent: nothing is played, the mixer is driven by hand and the stream goes to
a local mock server. Nothing leaves the machine. Run it while the game is open
and on screen to measure the real thing.
"""
import argparse
import ctypes
import multiprocessing
import os
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(HERE, "tools"))
# Throwaway settings folders, made once. `setdefault` would do nothing on
# Windows, where APPDATA is always set, and the busy processes re-import this
# file, so the folder is handed down rather than made again in each of them.
if not os.environ.get("DD_GAMELOAD_TMP"):
    os.environ["DD_GAMELOAD_TMP"] = tempfile.mkdtemp(prefix="dd-gameload-")
os.environ["APPDATA"] = os.environ["DD_GAMELOAD_TMP"]
os.environ["TGDROPDECK_DATA"] = os.environ["DD_GAMELOAD_TMP"]

import numpy as np

from dropdeck import constants as C
from dropdeck import dsp, proccapture, screen, streamout
try:
    from dropdeck import priority
except ImportError:                 # the release before this check existed
    priority = None
from dropdeck.mixer import Mixer
from dropdeck.picture import CardSource
from dropdeck.sources import Source, SourceGroup
from dropdeck.streamout import AirBus, RtmpDestination, Streamer
from mock_rtmp import MockRTMP

RATE = 48000
PERIOD = 480                    # 10 ms, what WASAPI shared asks for here
DEFAULT_PROGRAMS = ("Hearthstone.exe", "nvda.exe", "chrome.exe",
                    "foobar2000.exe", "reaper.exe", "Infamous.exe")


def _busy(stop_at):
    """One stand in for a game thread: spin until told the time is up."""
    x = 0
    while time.time() < stop_at:
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF


def _pro_audio():
    """Put the calling thread where Windows puts a sound card's callback."""
    try:
        avrt = ctypes.WinDLL("avrt")
        task = ctypes.c_ulong(0)
        return bool(avrt.AvSetMmThreadCharacteristicsW("Pro Audio",
                                                       ctypes.byref(task)))
    except Exception:
        return False


class StandInCamera:
    """A camera that never opens a camera: a moving picture at 720p30.

    The split picture's cost on the streaming thread is the composite, not
    the decode, which happens on the camera's own thread. So this hands out
    a fresh moving 1280x720 array thirty times a second, the shape a real
    camera reader hands over, and no light comes on in the room.
    """

    frames_read = 0
    error = ""

    def __init__(self):
        self._latest = None
        self._stop = threading.Event()
        threading.Thread(target=self._run, daemon=True,
                         name="dd-standin-camera").start()

    def _run(self):
        rng = np.random.default_rng(1)
        base = rng.integers(0, 255, (720, 1280, 3), dtype=np.uint8)
        n = 0
        while not self._stop.wait(1 / 30.0):
            n += 1
            self._latest = np.roll(base, n * 7, axis=1)
            self.frames_read += 1

    def frame(self, width, height):
        from dropdeck.picture import _letterbox, solid
        source = self._latest
        if source is None:
            return None
        if source.shape[:2] == (height, width):
            return source
        return _letterbox(source, solid(height, width, (0, 0, 0)))

    def latest(self):
        return self._latest

    def describe(self):
        return "a stand in camera"

    def close(self):
        self._stop.set()


def pct(values, q):
    return float(np.percentile(values, q)) if len(values) else 0.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("seconds", nargs="?", type=float, default=30.0)
    ap.add_argument("--programs", default=",".join(DEFAULT_PROGRAMS))
    ap.add_argument("--load", type=int, default=0)
    ap.add_argument("--encoder", default="")
    ap.add_argument("--picture", default="screen", choices=("screen", "split", "card"))
    ap.add_argument("--before", action="store_true")
    args = ap.parse_args()
    seconds = args.seconds

    if priority is None:
        args.before = True
    elif args.before:
        priority.disable_for_tests()
    else:
        priority.for_live_show(True)

    print("A live show under load for %.0f s, %s\n"
          % (seconds, "WITHOUT this release's protections" if args.before
             else "with this release's protections"))

    # ---------------------------------------------------------- sources --
    sources = []
    for exe in [p.strip() for p in args.programs.split(",") if p.strip()]:
        if not proccapture.is_running(exe):
            continue
        src = Source(name=exe, kind=Source.PROGRAM, program=exe,
                     samplerate=RATE)
        if src.start(samplerate=RATE):
            sources.append(src)
            print("  capturing %s" % exe)
        else:
            print("  note  %s would not capture: %s" % (exe, src.last_error))
    if not sources:
        print("  nothing to capture: open the game first")
        return 1
    group = SourceGroup(mic=None, sources=sources)

    mixer = Mixer(open_stream=False, samplerate=RATE)
    mixer.air_source = group
    try:
        bus = AirBus(RATE, cut=not args.before)
    except TypeError:               # the release before cut existed
        bus = AirBus(RATE)
    mixer.air_tap = bus

    # ---------------------------------------------------------- picture --
    if args.picture in ("screen", "split") and screen.available():
        picture = screen.ScreenSource(C.SCREEN_ALL, 1280, 720, 30)
        picture.start()
        if not picture.wait_ready(4.0):
            print("  note  the screen would not start: %s" % picture.error)
            picture = CardSource(name="Game load")
        elif args.picture == "split":
            picture = screen.SplitSource(picture, StandInCamera(),
                                         edge=(40, 60, 220),
                                         corner="top right")
    else:
        picture = CardSource(name="Game load")

    # ------------------------------------------------------------- load --
    stop_at = time.time() + seconds + 20
    hogs = [multiprocessing.Process(target=_busy, args=(stop_at,), daemon=True)
            for _ in range(args.load)]
    for hog in hogs:
        hog.start()

    # --------------------------------------------------- instrumentation --
    encode_ms = []
    feed_ms = []
    real_pump = RtmpDestination._pump_video
    real_feed = RtmpDestination.feed

    def timed_pump(self, audio_seconds=0.0):
        sent = self._frames_sent
        began = time.perf_counter()
        real_pump(self, audio_seconds)
        done = self._frames_sent - sent
        if done:
            encode_ms.append((time.perf_counter() - began) * 1000 / done)

    def timed_feed(self, block):
        began = time.perf_counter()
        real_feed(self, block)
        feed_ms.append((time.perf_counter() - began) * 1000)

    RtmpDestination._pump_video = timed_pump
    RtmpDestination.feed = timed_feed

    troubles = []
    with MockRTMP.spawn(seconds=seconds + 30) as server:
        settings = {"server": "rtmp",
                    "host": server.url.rsplit("/", 1)[0],
                    "password": server.url.rsplit("/", 1)[1],
                    "bitrate": 128, "video_width": 1280, "video_height": 720,
                    "video_fps": 30, "video_bitrate": 2500}
        if args.encoder:
            settings["video_encoder"] = args.encoder
        streamer = Streamer(bus, settings, video_source=picture,
                            on_trouble=troubles.append)
        streamer.processor = dsp.ProgramChain(RATE, even="gentle",
                                              ceiling_db=-2.0,
                                              held=lambda: False, on=True)
        streamer.start()
        for _ in range(100):
            if streamer.state == streamout.ON_AIR:
                break
            time.sleep(0.1)

        # ------------------------------------------------- the card --
        late = []
        took = []
        missed = [0]
        done = threading.Event()

        def card():
            _pro_audio()
            period = PERIOD / float(RATE)
            began = time.perf_counter()
            n = 0
            while not done.is_set():
                n += 1
                due = began + n * period
                while True:
                    now = time.perf_counter()
                    if now >= due:
                        break
                    left = due - now
                    if left > 0.002:
                        time.sleep(left - 0.0015)
                started = time.perf_counter()
                lag = (started - due) * 1000
                late.append(lag)
                # A shared mode WASAPI buffer here is about two periods, so
                # a callback more than a period late is a hole in the room.
                if lag > period * 1000:
                    missed[0] += 1
                mixer.render(PERIOD)
                took.append((time.perf_counter() - started) * 1000)

        worker = threading.Thread(target=card, name="dd-card", daemon=True)
        worker.start()
        time.sleep(seconds)
        done.set()
        worker.join(2)
        frames = getattr(streamer._destination, "_frames_sent", 0)
        shed = getattr(streamer._destination, "pictures_shed", 0)
        encoder = getattr(streamer._destination, "encoder_name", "")
        streamer.stop()

    RtmpDestination._pump_video = real_pump
    RtmpDestination.feed = real_feed
    for src in sources:
        src.stop()
    try:
        picture.close()
    except Exception:
        pass
    for hog in hogs:
        hog.terminate()

    # ----------------------------------------------------------- report --
    print("\nPrograms (what the listener hears as clicks):")
    holes = splices = 0
    for src in sources:
        ring = src.input._air
        holes += ring.holes
        splices += ring.rescues + ring.inserts
        print("  %-18s holes %4d  repeats %4d  rescues %4d  drops %4d  "
              "extra %.1f ms" % (src.program, ring.holes, ring.inserts,
                                 ring.rescues, ring.drops,
                                 ring._extra * 1000.0 / RATE))
    print("\nSound card (clicks in the room):")
    print("  callback late ms  median %.2f  p99 %.2f  max %.1f"
          % (pct(late, 50), pct(late, 99), max(late) if late else 0))
    print("  callbacks more than a period late  %d of %d"
          % (missed[0], len(late)))
    print("  render ms  median %.2f  p99 %.2f  max %.1f"
          % (pct(took, 50), pct(took, 99), max(took) if took else 0))
    print("\nStream (gaps on air):")
    print("  air bus dropped %d   backlog at end %.2f s" % (bus.dropped,
                                                         streamer.backlog))
    print("  feed ms  median %.2f  p99 %.2f  max %.1f"
          % (pct(feed_ms, 50), pct(feed_ms, 99),
             max(feed_ms) if feed_ms else 0))
    print("  video encode ms a frame  median %.2f  p99 %.2f"
          % (pct(encode_ms, 50), pct(encode_ms, 99)))
    print("  encoder %s   pictures given way to the sound %d"
          % (encoder, shed))
    print("  picture clock at frame %d of about %d, %d really encoded"
          % (frames, int(seconds * 30), frames - shed))
    print("  process priority raised: %s"
          % (priority.raised() if priority else "not in this release"))
    if troubles:
        print("  said: %s" % "; ".join(troubles))
    print("\nTOTAL program holes %d, splices %d, room misses %d, bus drops %d"
          % (holes, splices, missed[0], bus.dropped))
    return 0


if __name__ == "__main__":
    multiprocessing.freeze_support()
    sys.exit(main())
