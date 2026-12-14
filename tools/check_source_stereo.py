"""A real source on a real virtual cable: does stereo arrive as stereo.

Timaev_music, on Mastodon, 13 December 2026: a DJ program sent into a virtual
cable arrived in Drop Deck in mono and in TeamTalk in stereo.

`tests/test_4_0_2.py` hands a source its blocks by hand, which proves the
arithmetic and nothing about a sound card. This plays one tone on the left of
the cable's playback end and another on the right, opens a real `Source` on
the capture end exactly as the app does, drains its on air tap at real time
and measures each side of what came out.

Run it by hand. It needs VB-CABLE, and it puts two quiet tones through it for
a few seconds, so nothing else should be listening to the cable. Nothing is
played on the speakers.

    python tools/check_source_stereo.py
"""
from __future__ import annotations

import os
import sys
import time

import numpy as np
import sounddevice as sd

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from dropdeck import constants as C                    # noqa: E402
from dropdeck.sources import Source                    # noqa: E402

LEFT_HZ, RIGHT_HZ = 1000.0, 1500.0
AMP = 0.1
SECONDS = 4.0
RATE = 48000

CHECKS = []


def check(name, condition, detail=""):
    CHECKS.append((name, bool(condition)))
    print(("  ok   " if condition else "  FAIL ") + name
          + (("  " + str(detail)) if detail != "" else ""))


def find(part, want_input):
    """The cable's end under WASAPI, by name."""
    apis = sd.query_hostapis()
    for index, dev in enumerate(sd.query_devices()):
        if part.lower() not in dev["name"].lower():
            continue
        if "WASAPI" not in apis[dev["hostapi"]]["name"]:
            continue
        if (dev["max_input_channels"] if want_input
                else dev["max_output_channels"]) >= 2:
            return index, dev, apis[dev["hostapi"]]["name"]
    return None, None, None


def amount(side, hz, rate):
    side = side.astype(np.float64)
    window = np.hanning(len(side))
    spectrum = np.abs(np.fft.rfft(side * window)) / (window.sum() / 2.0)
    freqs = np.fft.rfftfreq(len(side), 1.0 / rate)
    at = int(np.argmin(np.abs(freqs - hz)))
    return float(spectrum[max(0, at - 3):at + 4].max())


def run(channel, play_index, play_rate, capture):
    """Play the two tones, capture them through a Source, return the air."""
    source = Source(name="Check", device_name=capture["name"],
                    device_hostapi="Windows WASAPI", channel=channel,
                    on_air=True, monitor=False, samplerate=RATE)
    phase = [0]

    def play(outdata, frames, _time, _status):
        t = (phase[0] + np.arange(frames)) / float(play_rate)
        phase[0] += frames
        outdata[:, 0] = AMP * np.sin(2 * np.pi * LEFT_HZ * t)
        outdata[:, 1] = AMP * np.sin(2 * np.pi * RIGHT_HZ * t)

    pieces = []
    with sd.OutputStream(device=play_index, samplerate=play_rate, channels=2,
                         dtype="float32", callback=play):
        if not source.start(RATE):
            print("  the source would not open: %s" % source.last_error)
            return None, source
        block = RATE // 100
        began = time.perf_counter()
        taken = 0
        while time.perf_counter() - began < SECONDS:
            due = int((time.perf_counter() - began) * RATE)
            while taken + block <= due:
                pieces.append(source.read_air(block))
                taken += block
            time.sleep(0.002)
        opened = (source.input.samplerate, source.input.channels_open,
                  source.input.opened_via)
        source.stop()
    source.close()
    air = np.concatenate(pieces)
    # The first second is the cable and the ring filling.
    return air[RATE:], opened


def main():
    play_index, play, _api = find("CABLE Input", want_input=False)
    _cap_index, capture, _api = find("CABLE Output", want_input=True)
    if play is None or capture is None:
        print("skipped: no two channel VB-CABLE under WASAPI on this machine")
        return 0
    play_rate = int(play["default_samplerate"])
    print("Playing into %s at %d Hz, capturing %s"
          % (play["name"], play_rate, capture["name"]))

    print("Stereo, as it arrives")
    air, opened = run("stereo", play_index, play_rate, capture)
    if air is None:
        return 1
    print("  opened at %d Hz, %d channels, through %s" % opened)
    ll, lr = amount(air[:, 0], LEFT_HZ, RATE), amount(air[:, 1], LEFT_HZ, RATE)
    rl, rr = amount(air[:, 0], RIGHT_HZ, RATE), amount(air[:, 1], RIGHT_HZ, RATE)
    check("the source opened the cable with two channels", opened[1] == 2)
    check("the left tone arrives on the left", ll > AMP * 0.7, "%.4f" % ll)
    check("the right tone arrives on the right", rr > AMP * 0.7, "%.4f" % rr)
    check("the left tone is at least 40 dB down on the right",
          lr < ll / 100.0, "%.5f" % lr)
    check("the right tone is at least 40 dB down on the left",
          rl < rr / 100.0, "%.5f" % rl)

    print("Both, mixed together to mono, which is what it did before")
    air, opened = run("mix", play_index, play_rate, capture)
    if air is None:
        return 1
    check("both sides are the same samples",
          np.array_equal(air[:, 0], air[:, 1]))
    check("and each tone is on both, at half",
          abs(amount(air[:, 0], LEFT_HZ, RATE) - AMP / 2) < AMP * 0.15
          and abs(amount(air[:, 1], RIGHT_HZ, RATE) - AMP / 2) < AMP * 0.15,
          "%.4f, %.4f" % (amount(air[:, 0], LEFT_HZ, RATE),
                          amount(air[:, 1], RIGHT_HZ, RATE)))

    failed = [n for n, ok in CHECKS if not ok]
    print()
    print("%d/%d checks passed" % (len(CHECKS) - len(failed), len(CHECKS)))
    for n in failed:
        print("  FAILED: " + n)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
