"""How long a key press takes to become sound, measured and not asked for.

    python tools/check_latency.py                    VB-CABLE, every way in
    python tools/check_latency.py "Speakers (X)"     a real card, shared ways
                                                     only, heard by loopback

A driver's own latency figure is what it hopes. This presses a key: a click a
few samples long goes into the output from a thread, at a random moment, and
the far end is recorded with the card's own clock on every block. The answer
is the time from the press to the click in the recording, so it includes
waiting for the next block, which is half of what a presenter feels and none
of what a driver reports.

Through a cable the figure includes the cable and Windows' recording side, the
same for every way in, so compare the rows. Nothing here can be heard: a cable
is silent, and on a real card the click is 60 dB down.
"""
import os
import random
import sys
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import sounddevice as sd  # noqa: E402

from dropdeck import fastaudio  # noqa: E402

PRESSES = 40
CABLE_IN = "CABLE Input (VB-Audio Virtual Cable)"
CABLE_OUT = "CABLE Output (VB-Audio Virtual Cable)"


def rate_of(name):
    api = [i for i, a in enumerate(sd.query_hostapis())
           if a["name"] == "Windows WASAPI"][0]
    for index, dev in enumerate(sd.query_devices()):
        if dev["hostapi"] == api and dev["name"] == name:
            return index, int(dev["default_samplerate"])
    raise SystemExit("no such card under WASAPI: %s" % name)


def measure(label, make, far, loop, level=0.5):
    """One way in. ``make(callback)`` gives a stream with start and close."""
    state = {"go": False}
    heard = []

    def play(outdata, frames, _time, _status):
        outdata.fill(0.0)
        if state["go"]:
            state["go"] = False
            outdata[:4] = level

    def listen(indata, frames, clock, _status):
        loud = np.flatnonzero(np.abs(indata[:, 0]) > level * 0.3)
        if len(loud):
            heard.append(clock + loud[0] / float(ear.samplerate))

    ear = fastaudio.FastInput(far, rate_of(far)[1] if not loop else 48000,
                              listen, loopback=loop)
    out = None
    try:
        ear.start()
        out = make(play)
        out.start()
        time.sleep(0.4)
        heard.clear()
        gaps = []
        for _ in range(PRESSES):
            time.sleep(random.uniform(0.05, 0.08))
            pressed = time.perf_counter()
            before = len(heard)
            state["go"] = True
            until = pressed + 0.6
            while len(heard) == before and time.perf_counter() < until:
                time.sleep(0.001)
            if len(heard) > before:
                gaps.append((heard[before] - pressed) * 1000.0)
        if not gaps:
            print("  %-46s nothing arrived" % label)
            return None
        said = getattr(out, "latency", 0.0) * 1000.0
        extra = ""
        if isinstance(out, fastaudio.FastOutput):
            extra = "  step %d, in hand %d, dry %d" % (
                out.step, out.spare, out.missed)
        print("  %-46s %5.1f ms typical, %5.1f worst, of %d  (says %.1f)%s"
              % (label, np.median(gaps), max(gaps), len(gaps), said, extra))
        return float(np.median(gaps))
    except Exception as exc:
        print("  %-46s would not open: %s" % (label, exc))
        return None
    finally:
        if out is not None:
            out.close()
        ear.close()


def main():
    name = sys.argv[1] if len(sys.argv) > 1 else CABLE_IN
    loop = name != CABLE_IN
    far = name if loop else CABLE_OUT
    level = 0.001 if loop else 0.5
    index, rate = rate_of(name)
    print("%s, %d Hz. Smallest shared step: %s"
          % (name, rate, fastaudio.smallest_shared_step(name)))
    measure("As it was: PortAudio, shared",
            lambda cb: sd.OutputStream(device=index, samplerate=rate,
                                       channels=2, dtype="float32",
                                       blocksize=0, callback=cb),
            far, loop, level)
    measure("Ours, shared, smallest step",
            lambda cb: fastaudio.FastOutput(name, rate, cb),
            far, loop, level)
    if not loop:
        for ms in (10, 5, 3):
            measure("Ours, card to itself, %d ms" % ms,
                    lambda cb: fastaudio.FastOutput(
                        name, rate, cb, mode=fastaudio.EXCLUSIVE,
                        step=int(rate * ms / 1000)),
                    far, loop, level)


if __name__ == "__main__":
    main()
