# The repository root is on the path already, put there by cross_check.py.
#
# The on air sound and loudness matching: dropdeck/dsp.py's ProgramChain and
# TruePeakCeiling and dropdeck/loudness.py, against the Mac's OnAirSound.swift
# and Loudness.swift, over the same input in the same blocks. The signal is
# built from a 32 bit LCG and math.sin, never numpy's generator or np.sin, so
# both sides make it from the same arithmetic and the same libm, then cast to
# single precision exactly as a sound card would hand it over.
#
# soundfile is stubbed when it is missing: constants.py imports audiofile,
# which imports it, and nothing here reads a file.
import math
import sys
import types

try:
    import soundfile  # noqa: F401
except Exception:
    sys.modules["soundfile"] = types.ModuleType("soundfile")

import numpy as np

from dropdeck import constants as C
from dropdeck import dsp, loudness
from dropdeck import slot as S

out = []


def f6(v):
    return "None" if v is None else "%.6f" % v


class LCG:
    def __init__(self, seed):
        self.s = seed

    def __call__(self):
        self.s = (self.s * 1664525 + 1013904223) & 0xFFFFFFFF
        return (self.s >> 8) / 16777216.0 * 2.0 - 1.0


def show(seconds, rate, seed=7):
    """Music-ish: a tone and noise, quiet, then loud, then in between, with
    a NaN, two infinities and a sample far over full scale thrown in."""
    noise = LCG(seed)
    frames = int(seconds * rate)
    data = np.zeros((frames, 2), dtype=np.float32)
    for i in range(frames):
        if i < 4 * rate:
            amp = 0.05
        elif i < 8 * rate:
            amp = 0.9
        elif i < 10 * rate:
            amp = 0.25
        else:
            amp = 0.6
        for c in range(2):
            nz = noise()
            v = amp * (0.6 * math.sin(2.0 * math.pi * 220.0 * i / rate + c * 0.3)
                       + 0.4 * nz)
            data[i, c] = v
    for at, c, v in ((100000, 0, float("nan")), (100001, 1, float("inf")),
                     (200000, 0, float("-inf")), (250000, 0, 3.0),
                     (250000, 1, -3.0)):
        if at < frames:
            data[at, c] = v
    return data


# ------------------------------------------------------------ the kernels --
kernels = dsp._tp_kernels(C.ONAIR_TP_HALF)
for t, kernel in enumerate(kernels):
    for j in (0, 5, 11, 12, 18, 23):
        out.append("kernel|%d|%d|%.12f" % (t, j, kernel[j]))

# ------------------------------------------------------------- the energy --
noise = LCG(3)
for rate in (44100, 48000, 96000):
    for n in (2, 3, 7, 441, 1152, 4410, 4800, 4801):
        block = np.zeros((n, 2), dtype=np.float32)
        for i in range(n):
            for c in range(2):
                block[i, c] = 0.5 * noise()
        out.append("energy|%d|%d|%.10g" % (rate, n, loudness.energy(block, rate)))

# ------------------------------------------------- integrated, two signals --
for name, rate, seconds in (("sine", 48000, 5), ("show", 44100, 12)):
    if name == "sine":
        frames = rate * seconds
        data = np.zeros((frames, 2), dtype=np.float32)
        for i in range(frames):
            v = 0.1 * math.sin(2.0 * math.pi * 997.0 * i / rate)
            data[i, 0] = v
            data[i, 1] = v
    else:
        data = np.nan_to_num(show(seconds, rate), nan=0.0, posinf=1.0,
                             neginf=-1.0)
    piece = max(1, int(round(rate * loudness.PIECE_SECONDS)))
    energies, counts = [], []
    for at in range(0, len(data), piece):
        chunk = data[at:at + piece]
        energies.append(loudness.energy(chunk, rate))
        counts.append(len(chunk))
    out.append("integrated|%s|%s" % (name, f6(loudness.integrated(energies, counts))))
out.append("integrated|short|%s" % f6(loudness.integrated([1.0, 1.0, 1.0], [10, 10, 10])))
out.append("integrated|silent|%s" % f6(loudness.integrated([0.0] * 8, [4800] * 8)))
out.append("lufs|%s|%s|%s" % (f6(loudness.lufs(0.0, 10)), f6(loudness.lufs(1.0, 0)),
                              f6(loudness.lufs(3.5, 4800))))

# ------------------------------------------------------- the matched trim --
for level, peak in ((-6.0, -0.1), (-30.0, -10.0), (-24.0, -3.0), (-40.0, None),
                    (-2.0, -1.0), (None, None), (-18.0, -5.0), (-20.0, 0.5),
                    (-19.0, -9.0)):
    out.append("matched|%s|%s|%s" % (f6(level), f6(peak),
                                     f6(loudness.matched_trim(level, peak))))

# ---------------------------------------------------------- the trim used --
ITEMS = (
    # own, set, path, for, level, peak, verified
    (0.0, False, "/a.wav", "/a.wav", -30.0, -10.0, True),
    (0.0, False, "/a.wav", "/a.wav", -30.0, -10.0, False),
    (0.0, False, "/a.wav", "/a.wav", -6.0, -0.1, False),
    (0.0, True, "/a.wav", "/a.wav", -6.0, -0.1, True),
    (-3.0, False, "/a.wav", "/a.wav", -6.0, -0.1, True),
    (0.0, False, "/b.wav", "/a.wav", -6.0, -0.1, True),
    (0.0, False, "/a.wav", None, None, None, False),
)
for k, (own, was_set, path, held, level, peak, verified) in enumerate(ITEMS):
    item = types.SimpleNamespace(trim_db=own, trim_set=was_set, filepath=path,
                                 loudness_for=held, loudness=level, peak_db=peak,
                                 loudness_verified=verified)
    for matching in (True, False):
        out.append("trimfor|%d|%s|%s" % (k, matching,
                                         f6(loudness.trim_for(item, matching))))

# ----------------------------------------------- what a board file carries --
BOARDS = (
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": -14.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": None,
     "peak_db": -40.0},
    {"loudness_checked": False, "loudness_stamp": [10, 20], "loudness": -14.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, True], "loudness": -14.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, 2.5], "loudness": -14.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, -1], "loudness": -14.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": -80.0,
     "peak_db": -1.0},
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": 2.0,
     "peak_db": -9.0},
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": -14.0},
    {"loudness_checked": True, "loudness_stamp": [10, 20], "loudness": "x",
     "peak_db": -1.0},
)
for k, data in enumerate(BOARDS):
    item = types.SimpleNamespace(filepath="/c.wav", loudness_for=None,
                                 loudness=None, peak_db=None,
                                 loudness_stamp=None, loudness_verified=False)
    S.take_loudness(item, data)
    out.append("take|%d|%s|%s|%s|%s|%s" % (
        k, item.loudness_for, f6(item.loudness), f6(item.peak_db),
        list(item.loudness_stamp) if item.loudness_stamp else None,
        item.loudness_verified))
for k, data in enumerate(({"trim_set": True, "trim_db": 0.0},
                          {"trim_set": False, "trim_db": -4.0},
                          {"trim_db": -4.0}, {"trim_db": 0.0}, {},
                          {"trim_set": 1, "trim_db": 0.0})):
    out.append("trimset|%d|%s" % (k, S.trim_was_set(data)))

# ---------------------------------------------------------- the ceiling --
rate = 48000
data = np.nan_to_num(show(6, rate, seed=11), nan=0.0, posinf=1.0, neginf=-1.0)
data = np.clip(data * 2.0, -6.0, 6.0).astype(np.float32)
ceiling = dsp.TruePeakCeiling(rate, -1.0, C.ONAIR_CEILING_RELEASE_MS)
sizes = (300, 1024, 77, 4096, 1, 513)
at = 0
k = 0
produced = []
while at < len(data):
    n = min(sizes[k % len(sizes)], len(data) - at)
    got = ceiling.process(data[at:at + n])
    produced.append(got)
    out.append("ceilgain|%d|%s" % (k, f6(ceiling._gain_db)))
    at += n
    k += 1
produced = np.concatenate(produced)
for i in range(0, len(produced), 101):
    out.append("ceil|%d|%s|%s" % (i, f6(float(produced[i, 0])),
                                  f6(float(produced[i, 1]))))

# ------------------------------------------------------------ the chains --
data = show(12, rate, seed=5)
for name, even, ceiling_db in (("A", "gentle", None), ("B", "firm", None),
                               ("C", "off", -6.0)):
    held = [False]
    chain = dsp.ProgramChain(rate, even=even, ceiling_db=ceiling_db,
                             held=lambda: held[0], on=True)
    out.append("chain|%s|ceiling|%s" % (name, f6(chain.ceiling_db)))
    block = 1024
    produced = []
    for k, at in enumerate(range(0, len(data), block)):
        held[0] = 200 <= k < 260
        if k == 300:
            chain.configure(on=False)
        if k == 330:
            chain.configure(on=True)
        got = chain.process(data[at:at + block].copy())
        produced.append(np.asarray(got, dtype=np.float32))
        out.append("chain|%s|%d|%s|%s|%s" % (name, k, f6(chain.gain_db),
                                             "None" if chain.loudness is None
                                             else "%.4f" % chain.loudness,
                                             f6(chain._wet)))
    produced = np.concatenate(produced)
    out.append("chain|%s|finite|%s" % (name, bool(np.all(np.isfinite(produced)))))
    for i in range(0, len(produced), 211):
        out.append("chains|%s|%d|%s|%s" % (name, i, f6(float(produced[i, 0])),
                                           f6(float(produced[i, 1]))))

print("\n".join(out))
