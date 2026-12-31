"""How late your own voice is in your ears, measured through real cards.

    python tools/check_voice_delay.py "Speakers (Realtek(R) Audio)"

A click goes down VB-CABLE as though it were a microphone. The app's own
MicInput hears it, monitored through the app's own Mixer into the card named,
and the card is heard by loopback. The answer is from the click leaving the
cable to the click leaving the card, by Windows' clock at both ends, on
Ordinary and on Quick. Nothing is audible: the click is 54 dB down at the
card. Uses a settings folder of its own.
"""
import os
import random
import sys
import tempfile
import time

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.environ["APPDATA"] = tempfile.mkdtemp(prefix="dropdeck-voice-")
os.environ["TGDROPDECK_DATA"] = os.environ["APPDATA"]

import sounddevice as sd  # noqa: E402

from dropdeck import fastaudio, micinput, mixer, speed  # noqa: E402

CABLE_IN = "CABLE Input (VB-Audio Virtual Cable)"
CABLE_OUT = "CABLE Output (VB-Audio Virtual Cable)"
CLICKS = 30


def find(devices, name):
    for dev in devices:
        if dev["name"] == name and dev["hostapi"] == speed.WASAPI:
            return dev["index"], dev["samplerate"]
    raise SystemExit("not here under WASAPI: " + name)


def run(choice, card):
    speed.save(choice=choice)
    out_index, _rate = find(mixer.output_devices(), card)
    cable, cable_rate = find(mixer.output_devices(), CABLE_IN)
    mic_index, _rate = find(micinput.input_devices(), CABLE_OUT)
    state = {"go": False}
    left, heard = [], []

    def click(outdata, _frames, _when, _status):
        outdata.fill(0.0)
        if state["go"]:
            state["go"] = False
            outdata[:24] = 0.9

    def watch(store, level, rate_of):
        def callback(indata, _frames, clock, _status):
            loud = np.flatnonzero(np.abs(indata[:, 0]) > level)
            if len(loud):
                store.append(clock + loud[0] / float(rate_of()))
        return callback

    group = mixer.MixerGroup(bank_devices={b: out_index for b in range(1, 5)})
    mic = micinput.MicInput(duck_bus=group.duck_bus,
                            samplerate=group.samplerate, device=mic_index,
                            gain_db=-54.0, monitor=True)
    group.monitor_source = mic
    if not mic.start():
        raise SystemExit(mic.last_error)
    near = fastaudio.FastInput(CABLE_OUT, 44100, None)
    near._callback = watch(left, 0.2, lambda: near.samplerate)
    near.samplerate = int(sd.query_devices(mic_index)["default_samplerate"])
    far = fastaudio.FastInput(card, 48000, None, loopback=True)
    far._callback = watch(heard, 0.0004, lambda: far.samplerate)
    source = sd.OutputStream(device=cable, samplerate=cable_rate, channels=2,
                             dtype="float32", blocksize=0, callback=click)
    try:
        near.start()
        far.start()
        source.start()
        time.sleep(3.0)              # the ring settles over its first windows
        gaps = []
        for _ in range(CLICKS):
            del left[:], heard[:]
            state["go"] = True
            time.sleep(0.25 + random.uniform(0, 0.03))
            if left and heard:
                gaps.append((heard[0] - left[0]) * 1000.0)
        ring = mic._monitor
        said = group.primary.delay * 1000
        print("%-9s your voice %5.1f ms typical, %5.1f worst, of %d. Key to "
              "sound says %.1f. Holes %d, repeats %d, drops %d, %s"
              % (choice, np.median(gaps) if gaps else -1,
                 max(gaps) if gaps else -1, len(gaps), said, ring.holes,
                 ring.rescues + ring.inserts, ring.drops,
                 group.keeping_up()))
        print("   ", type(group.primary.stream).__name__,
              type(mic.stream).__name__, group.take_notices())
    finally:
        for thing in (source, near, far, mic, group):
            thing.close()


if __name__ == "__main__":
    name = sys.argv[1] if len(sys.argv) > 1 else "Speakers (Realtek(R) Audio)"
    for how in (speed.ORDINARY, speed.QUICK, speed.ORDINARY, speed.QUICK):
        run(how, name)
