"""4.0.2: a sound card or cable source can stay in stereo.

    python tools/run_private.py tests/test_4_0_2.py

Timaev_music, on Mastodon, 13 December 2026: "I'm sending audio from the
vertual DJ to this vertual audio cable. Here's the interesting part: the audio
from this cable is sent to the TG Drop Deck in mono. But if, for example, I
select this cable in TeamTalk, the audio goes to stereo."

He was right and it was not his cable. A source is a `MicInput`, and a
`MicInput` has always folded a two channel input down to one and sent that one
up the middle of both sides, which is right for a voice and wrong for music.
The three choices a source had were all mono.

No device is opened here. Every input is driven by handing its callback blocks
of samples, the same trick test_sources uses. `tools/check_source_stereo.py`
is the counterpart that goes through a real cable.
"""

import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.environ["APPDATA"] = tempfile.mkdtemp(prefix="dropdeck-402-")
os.environ["TGDROPDECK_DATA"] = tempfile.mkdtemp(prefix="dropdeck-402d-")

import numpy as np
import wx

from dropdeck import constants as C
from dropdeck import dialogs
from dropdeck.board import Board
from dropdeck.micinput import CHANNELS, MicInput
from dropdeck.sources import Source, SourceGroup

CHECKS = []
RATE = 48000
# Both sit exactly on a bin of the 8192 point transform used to measure them.
LEFT_HZ, RIGHT_HZ = 937.5, 1500.0


def check(name, condition, detail=""):
    CHECKS.append((name, bool(condition)))
    print(("  ok   " if condition else "  FAIL ") + name
          + (("  " + str(detail)) if detail != "" else ""))


def ready(source, rate=RATE, out=RATE):
    """A source that behaves as though its two channel device were open."""
    inp = source.input
    inp.output_rate = out
    inp.samplerate = rate
    inp.channels_open = 2
    inp.monitor = True
    inp.on_air = True
    inp.stream = object()
    inp._reset_ring()


def feed(source, blocks=40, amp=0.3, rate=RATE, left=LEFT_HZ, right=RIGHT_HZ,
         width=2):
    """One tone on the left and another on the right, as a card hands it."""
    for i in range(blocks):
        t = np.arange(i * C.BLOCKSIZE, (i + 1) * C.BLOCKSIZE) / float(rate)
        sides = [amp * np.sin(2 * np.pi * left * t),
                 amp * np.sin(2 * np.pi * right * t)]
        while len(sides) < width:
            sides.append(0.9 * np.sin(2 * np.pi * 3000.0 * t))
        pair = np.stack(sides[:width], axis=1).astype(np.float32)
        source.input._callback(pair, C.BLOCKSIZE, None, None)


def amount(side, hz, rate=RATE):
    """The amplitude of one frequency on one side."""
    side = side.astype(np.float64)
    window = np.hanning(len(side))
    spectrum = np.abs(np.fft.rfft(side * window)) / (window.sum() / 2.0)
    freqs = np.fft.rfftfreq(len(side), 1.0 / rate)
    at = int(np.argmin(np.abs(freqs - hz)))
    return float(spectrum[max(0, at - 2):at + 3].max())


def taken(source, what="read_air", frames=8192):
    return getattr(source, what)(frames)


print("A source set to stereo keeps its two sides apart")

music = Source(name="DJ", device_name="CABLE Output", channel="stereo",
               samplerate=RATE)
check("stereo is a choice a source can hold", music.channel == "stereo")
ready(music)
feed(music)
air = taken(music)
check("the block is two channels wide", air.shape == (8192, CHANNELS),
      air.shape)
check("the left tone is on the left at full level",
      abs(amount(air[:, 0], LEFT_HZ) - 0.3) < 0.01,
      "%.3f" % amount(air[:, 0], LEFT_HZ))
check("and the right tone is on the right at full level",
      abs(amount(air[:, 1], RIGHT_HZ) - 0.3) < 0.01,
      "%.3f" % amount(air[:, 1], RIGHT_HZ))
check("the left tone is not on the right",
      amount(air[:, 1], LEFT_HZ) < 0.001,
      "%.5f" % amount(air[:, 1], LEFT_HZ))
check("and the right tone is not on the left",
      amount(air[:, 0], RIGHT_HZ) < 0.001,
      "%.5f" % amount(air[:, 0], RIGHT_HZ))
heard = taken(music, "read")
check("what you hear yourself is in stereo too",
      amount(heard[:, 0], LEFT_HZ) > 0.29
      and amount(heard[:, 1], LEFT_HZ) < 0.001
      and amount(heard[:, 1], RIGHT_HZ) > 0.29)
check("the level readout is the louder side, not a sum",
      0.29 < music.peak < 0.31, "%.3f" % music.peak)

print("The gain reaches both sides")

music.gain_db = -6.0
feed(music)
taken(music)                      # what was written before the gain moved
feed(music)
air = taken(music)
want = 0.3 * 10 ** (-6.0 / 20.0)
check("left is 6 dB down", abs(amount(air[:, 0], LEFT_HZ) - want) < 0.01,
      "%.3f against %.3f" % (amount(air[:, 0], LEFT_HZ), want))
check("right is 6 dB down", abs(amount(air[:, 1], RIGHT_HZ) - want) < 0.01)
music.gain_db = 0.0

print("A cable at another rate is still in stereo")

slow = Source(name="DJ 44", device_name="CABLE Output", channel="stereo",
              samplerate=RATE)
ready(slow, rate=44100, out=RATE)
check("it is being resampled", slow.input.resampling)
feed(slow, blocks=60, rate=44100)
air = taken(slow)
check("left tone on the left after the rate change",
      amount(air[:, 0], LEFT_HZ) > 0.28 and amount(air[:, 1], LEFT_HZ) < 0.003,
      "%.3f and %.5f" % (amount(air[:, 0], LEFT_HZ),
                         amount(air[:, 1], LEFT_HZ)))
check("right tone on the right after the rate change",
      amount(air[:, 1], RIGHT_HZ) > 0.28
      and amount(air[:, 0], RIGHT_HZ) < 0.003)

print("A device with one channel, or more than two")

single = Source(name="Mono card", device_name="Mic", channel="stereo",
                samplerate=RATE)
ready(single)
for i in range(40):
    t = np.arange(i * C.BLOCKSIZE, (i + 1) * C.BLOCKSIZE) / float(RATE)
    wave = (0.3 * np.sin(2 * np.pi * LEFT_HZ * t)).astype(np.float32)
    single.input._callback(wave[:, None], C.BLOCKSIZE, None, None)
air = taken(single)
check("one channel goes up the middle of both, as it always did",
      amount(air[:, 0], LEFT_HZ) > 0.29 and amount(air[:, 1], LEFT_HZ) > 0.29)

wide = Source(name="Eight", device_name="CABLE Output", channel="stereo",
              samplerate=RATE)
ready(wide)
feed(wide, width=8)
air = taken(wide)
check("eight channels: the first pair is taken and nothing else",
      air.shape[1] == CHANNELS and amount(air[:, 0], 3000.0) < 0.001
      and amount(air[:, 1], 3000.0) < 0.001
      and amount(air[:, 0], LEFT_HZ) > 0.29)

print("The three choices that were there send what they sent")

for key, left_want, right_want in (("mix", 0.15, 0.15), ("left", 0.3, 0.0),
                                   ("right", 0.0, 0.3)):
    old = Source(name=key, device_name="CABLE Output", channel=key,
                 samplerate=RATE)
    ready(old)
    feed(old)
    air = taken(old)
    check("%s: both sides carry the same thing" % key,
          np.array_equal(air[:, 0], air[:, 1]))
    check("%s: at the level it always was" % key,
          abs(amount(air[:, 0], LEFT_HZ) - left_want) < 0.01
          and abs(amount(air[:, 0], RIGHT_HZ) - right_want) < 0.01,
          "%.3f, %.3f" % (amount(air[:, 0], LEFT_HZ),
                          amount(air[:, 0], RIGHT_HZ)))

print("A board that exists keeps what it had, and a new source is stereo")

check("a source saved before this has no say and stays mixed",
      Source.from_dict({"name": "Old", "device_name": "CABLE Output"}).channel
      == "mix")
check("one saved as mix stays mix",
      Source.from_dict({"channel": "mix"}).channel == "mix")
check("nonsense still falls back to mix",
      Source.from_dict({"channel": "sideways"}).channel == "mix")
back = Source.from_dict(music.to_dict())
check("stereo survives being written down and read back",
      back.channel == "stereo")
check("a program source has no side to choose and says so",
      Source(kind=Source.PROGRAM, program="x.exe", channel="stereo").channel
      == "mix")
check("the default for a new source is stereo",
      C.DEFAULT_SOURCE_CHANNEL == "stereo")

path = os.path.join(tempfile.mkdtemp(prefix="dropdeck-402b-"), "board.json")
board = Board()
board.path = path
board.sources = [music.to_dict()]
board.save()
again = Board.load(path)
check("and it survives the board file",
      [entry.get("channel") for entry in again.sources] == ["stereo"],
      again.sources)

print("The microphone is not offered it")

check("stereo is not a microphone channel",
      "stereo" not in C.MIC_CHANNEL_KEYS)
import json
mic_path = os.path.join(os.path.dirname(path), "mic.json")
with open(path, encoding="utf-8") as handle:
    raw = json.load(handle)
raw["mic_channel"] = "stereo"
with open(mic_path, "w", encoding="utf-8") as handle:
    json.dump(raw, handle)
check("a board asking for a stereo microphone gets mix",
      Board.load(mic_path).mic_channel == "mix",
      Board.load(mic_path).mic_channel)
voice = MicInput(samplerate=RATE)
check("a microphone still starts on the side with a voice on it",
      voice.channel == C.DEFAULT_MIC_CHANNEL)

print("In the sum that goes to air")

group = SourceGroup(sources=[music])
feed(music)
taken(music)
feed(music)
block, less = group.read_air_minus(4096, minus=music)
check("the on air sum carries the two sides apart",
      amount(block[:, 0], LEFT_HZ) > 0.29
      and amount(block[:, 1], LEFT_HZ) < 0.001)
check("and mix minus still takes the whole of it out",
      float(np.abs(less).max()) < 1e-6, float(np.abs(less).max()))

print("The Audio sources window")

app = wx.App(redirect=False)
spoken = []
entries = [{"name": "Old cable", "kind": "device",
            "device_name": "CABLE Output", "device_hostapi": "",
            "program": "", "gain_db": 0.0, "channel": "mix",
            "delay_ms": 0.0, "on_air": True, "monitor": False},
           {"name": "Odd", "kind": "device", "device_name": "",
            "device_hostapi": "", "program": "", "gain_db": 0.0,
            "channel": "sideways", "delay_ms": 0.0, "on_air": True,
            "monitor": False}]
dialog = dialogs.SourcesDialog(None, entries)
dialog._speak = spoken.append
labels = [dialog.channel.GetString(i)
          for i in range(dialog.channel.GetCount())]
check("Which channel offers stereo first, then mono, then each side",
      labels == ["Stereo, as it arrives", "Both, mixed together to mono",
                 "Left only", "Right only"], labels)
check("no label has a dash in it",
      not any(ch in label for label in labels
              for ch in (chr(0x2013), chr(0x2014))))
check("a source that was mixed shows as mixed",
      dialog.channel.GetStringSelection() == "Both, mixed together to mono",
      dialog.channel.GetStringSelection())
dialog.list.Select(1)
dialog._load()
check("a channel it does not know shows as mixed, not as stereo",
      dialog.channel.GetStringSelection() == "Both, mixed together to mono",
      dialog.channel.GetStringSelection())
dialog._on_add(None)
check("a source that is added starts on stereo",
      dialog.entries[-1]["channel"] == "stereo"
      and dialog.channel.GetStringSelection() == "Stereo, as it arrives",
      dialog.channel.GetStringSelection())
dialog.list.Select(0)
dialog._load()
dialog.channel.SetSelection(0)
event = wx.CommandEvent(wx.wxEVT_CHOICE, dialog.channel.GetId())
dialog._on_edit(event)
check("choosing stereo on the old one is written into its row",
      dialog.result[0]["channel"] == "stereo", dialog.result[0])
made = Source.from_dict(dialog.result[0], RATE)
check("and the source made from that row is in stereo",
      made.input.channel == "stereo")
check("the control still has its name for a screen reader",
      dialog.channel.GetName() == "Which channel", dialog.channel.GetName())
row = dict(dialog.result[0])
dialog.Destroy()
app.Yield()

print("From the window to the running app and the board file")

from dropdeck.ui import DropDeckFrame

frame = DropDeckFrame()
row["device_name"] = "A cable that is not on this machine"
frame.apply_sources([row], quiet=True)
check("the running source is in stereo",
      [s.input.channel for s in frame.sources] == ["stereo"],
      [s.input.channel for s in frame.sources])
check("the board holds it", frame.board.sources[0]["channel"] == "stereo")
check("the sum that goes to air is reading that source",
      frame.source_group.sources == frame.sources)
live = frame.sources[0]
ready(live, rate=live.input.output_rate, out=live.input.output_rate)
feed(live, rate=live.input.output_rate)
air = frame.source_group.read_air(8192)
check("and what the app would send has the two sides apart",
      amount(air[:, 0], LEFT_HZ, live.input.output_rate) > 0.25
      and amount(air[:, 1], LEFT_HZ, live.input.output_rate) < 0.003
      and amount(air[:, 1], RIGHT_HZ, live.input.output_rate) > 0.25,
      "%d Hz" % live.input.output_rate)
live.input.stream = None
frame.sources = []
frame.source_group.sources = []
frame.stop_background_work()
frame.Destroy()
app.Yield()

check("the help says how to get stereo",
      "Stereo, as it arrives" in " ".join(C.KEYBOARD_HELP.split())
      and "mixed together to mono" in " ".join(C.KEYBOARD_HELP.split()))

failed = [n for n, ok in CHECKS if not ok]
print()
print("%d/%d checks passed" % (len(CHECKS) - len(failed), len(CHECKS)))
if failed:
    for n in failed:
        print("  FAILED: " + n)
    sys.exit(1)
