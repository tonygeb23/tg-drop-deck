"""4.1.0: quicker sound. The small Windows step, a card to itself, and ASIO.

    python tools/run_private.py tests/test_4_1_0.py

Kevin Reeves, 31 December 2026: "are there steps I can take to lower the
latency on my machine so that I can try and hear what is going out on the air
a little bit snappier?"

No real card or driver is opened quickly here: the ASIO library, the quick
streams and the timed ways are stand-ins. `tools/check_latency.py` and
`tools/check_voice_delay.py` are the counterparts that measure real cards.
"""

import os
import sys
import tempfile
import threading
import types

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.environ["APPDATA"] = tempfile.mkdtemp(prefix="dropdeck-410-")
os.environ["TGDROPDECK_DATA"] = tempfile.mkdtemp(prefix="dropdeck-410d-")

import numpy as np
import wx

from dropdeck import (asiohost, board, fastaudio, micinput, mixer, priority,
                      send, speed)
from dropdeck import constants as C
from dropdeck.engine import CHANNELS

CHECKS = []


def check(name, condition, detail=""):
    CHECKS.append((name, bool(condition)))
    print(("  ok   " if condition else "  FAIL ") + name
          + (("  " + str(detail)) if detail != "" else ""))


print("What this computer is set to")
check("everybody starts on Ordinary", speed.choice() == speed.ORDINARY)
check("and Ordinary opens nothing of ours", speed.output(
    0, 48000, None) == (None, "") and speed.input(0, 48000, 2, None) is None)
speed.save(choice=speed.QUICK, asio_block=64, own={"Desk": 5})
speed.forget()
check("a choice survives a restart",
      speed.settings()["choice"] == "quick"
      and speed.settings()["asio_block"] == 64
      and speed.settings()["own"] == {"Desk": 5})
check("and is nowhere in a board, which people send each other",
      "asio_block" not in str(board.Board().to_dict())
      and "speed" not in board.Board().to_dict())
state = board.machine_state()
state["speed"] = {"choice": "warp", "asio_block": 7, "own": {"X": 1},
                  "asio": [3]}
board.save_machine_state(state)
speed.forget()
check("nonsense in the file is Ordinary, not a crash",
      speed.settings() == {"choice": "ordinary", "asio_block": 128,
                           "own": {}, "asio": {}})

for damaged in ({}, [], {"choice": []}, {"own": {"X": [3]}},
                {"asio": {"X": {"in": "two"}}}, {"asio_block": [1]}):
    board.save_machine_state(dict(board.machine_state(), speed=damaged))
    speed.forget()
    try:
        fine = speed.settings()["choice"] == "ordinary"
    except Exception as exc:
        fine = False
        print(repr(exc))
    check("  nor is %s" % damaged, fine)

print("\nA card is only taken from Windows when it is not Windows' own")
real_default = speed.default_card
speed.default_card = lambda: "Speakers (Realtek(R) Audio)"
check("never the card the screen reader is probably using",
      not speed.may_own("Speakers (Realtek(R) Audio)"))
check("another card may be", speed.may_own("Speakers (Scarlett)"))
speed.default_card = lambda: ""
check("and not when Windows will not say which is its own",
      not speed.may_own("Speakers (Scarlett)"))
speed.default_card = real_default
from dropdeck import routing  # noqa: E402
check("a virtual cable is always played the ordinary way",
      routing.is_cable("CABLE Input (VB-Audio Virtual Cable)")
      and routing.is_cable("Line 1 (Virtual Audio Cable)")
      and not routing.is_cable("Speakers (Realtek(R) Audio)"))

print("\nThe card's own numbers")
sound = np.array([[0.5, -0.5], [1.5, -1.5], [0.0, 1.0]], dtype=np.float32)
for shape in ("float32", "int32", "int24in32", "int24", "int16"):
    raw = fastaudio.to_card(sound, shape)
    back = fastaudio.from_card(raw.ctypes.data, 3, 2, shape)
    want = sound if shape == "float32" else np.clip(sound, -1, 1)
    check("%s there and back, and never wrapping round" % shape,
          np.abs(back - want).max() < 1e-4, np.abs(back - want).max())

print("\nA quick way that fails is the ordinary way, said once")


class Dead:
    def __init__(self, *_a, **_k):
        self.closed = False

    def start(self):
        raise fastaudio.FastAudioError("the card is not there")

    def close(self):
        self.closed = True


class Plain:
    """Stands in for sounddevice's stream."""
    made = []

    def __init__(self, **kw):
        self.kw, self.active, self.latency = kw, False, 0.022
        Plain.made.append(self)

    def start(self):
        self.active = True

    def stop(self):
        self.active = False

    close = abort = stop


speed.save(choice=speed.QUICK)
kept = (fastaudio.FastOutput, fastaudio.FastInput, speed.wasapi_card,
        mixer.sd.OutputStream, micinput.sd.InputStream)
fastaudio.FastOutput = fastaudio.FastInput = Dead
speed.wasapi_card = lambda index, way="output": ("Desk", 0)
mixer.sd.OutputStream = Plain
micinput.sd.InputStream = Plain
group = mixer.MixerGroup(bank_devices={b: 0 for b in range(1, 5)})
check("the card opens anyway", group.is_running
      and isinstance(group.primary.stream, Plain))
notes = group.take_notices()
check("and why it is slower is said", len(notes) == 1
      and "the card is not there" in notes[0], notes)
group.set_bank_devices(group.bank_devices)
check("once, and not on every change after", group.take_notices() == [])
check("Python's waits stay as they were when nothing is quick",
      not priority.fine_timer())
mic = micinput.MicInput(samplerate=48000, device=0)
check("a microphone does the same", mic.start()
      and isinstance(mic.stream, Plain), mic.last_error)
check("and keeps the ordinary amount in hand",
      mic._monitor.margin_seconds == C.RING_MARGIN_SECONDS)
mic.close()
group.close()

print("\nA quick card that dies is opened again")


class Quick(Plain):
    missed = 0
    error = None

    def __init__(self, name, samplerate, callback, channels=2, **kw):
        super().__init__(**kw)
        self.samplerate = samplerate

    def prove(self):
        pass


fastaudio.FastOutput = fastaudio.FastInput = Quick
was = sys.getswitchinterval()
group = mixer.MixerGroup(bank_devices={b: 0 for b in range(1, 5)})
check("it is open the quick way", group.primary.quick)
check("Python hands over sooner while it is",
      sys.getswitchinterval() < was)
check("nothing is mended while it runs", group.mend() == [])
group.primary.stream.active = False
check("one that stopped is", len(group.mend()) == 1
      and group.primary.stream.active)
mic = micinput.MicInput(samplerate=48000, device=0)
mic.start()
check("the microphone keeps less in hand",
      mic._monitor.margin_seconds == C.QUICK_RING_MARGIN_SECONDS)
check("but what goes on the air keeps what it had",
      mic._air.margin_seconds == C.RING_MARGIN_SECONDS)
mic.close()
group.rest()
check("letting go of the cards lets go of them all", not group.is_running)
check("and puts Python's waits back",
      abs(sys.getswitchinterval() - was) < 1e-6)
group.close()
(fastaudio.FastOutput, fastaudio.FastInput, speed.wasapi_card,
 mixer.sd.OutputStream, micinput.sd.InputStream) = kept

print("\nThe send and the monitor start short and grow if they must")
out = send.Send(device=None, samplerate=48000, open_stream=False)
check("the send starts at 60 ms", out._prime_frames == 2880)
block = np.zeros((480, CHANNELS), dtype=np.float32)
for _ in range(12):
    out._primed = True
    out._callback(block, 480, None, None)
check("each time it runs dry it keeps more, to 250 ms and no further",
      out._prime_frames == 12000, out._prime_frames)
speed.save(choice=speed.ORDINARY)
out = send.Send(device=None, samplerate=48000, open_stream=False)
check("on Ordinary it is what it always was", out._prime_frames == 12000
      and out.blocksize == C.SEND_BLOCKSIZE)

print("\nASIO: one stream, in and out in one pass")


class FakeAsio:
    """The library, with one driver of four channels in and four out."""

    def __init__(self):
        self.streams = []
        self._libname = "fake-asio.dll"

    def query_hostapis(self):
        return [{"name": "ASIO", "devices": [0]}]

    def query_devices(self, _index):
        return {"name": "Desk ASIO", "max_input_channels": 4,
                "max_output_channels": 4, "default_samplerate": 44100.0}

    def check_output_settings(self, **_kw):
        pass

    check_input_settings = check_output_settings

    def _terminate(self):
        pass

    _initialize = _terminate

    def Stream(self, callback=None, latency=None, **kw):
        stream = types.SimpleNamespace(
            active=False, latency=(0.002, 0.003), callback=callback,
            wait=latency)
        stream.start = lambda: setattr(stream, "active", True)
        stream.stop = stream.close = lambda: setattr(stream, "active", False)
        self.streams.append(stream)
        return stream


fake = FakeAsio()
asiohost._library = fake
asiohost.drivers = lambda: ["Desk ASIO", "Other ASIO"]
asiohost.known.update({"Desk ASIO": {"in": 4, "out": 4},
                       "Other ASIO": {"in": 2, "out": 0}})
names = [d["name"] for d in mixer.output_devices()
         if d["hostapi"] == "ASIO"]
check("its pairs are in the output list, and a driver with none is not",
      names == ["Desk ASIO", "Desk ASIO, outputs 3 and 4"], names)
asiohost.drivers = lambda: ["Desk ASIO", "Never Plugged In", "Other ASIO"]
check("nor one that has never answered on this computer",
      not any("Never" in d["name"] for d in mixer.output_devices()
              + micinput.input_devices()))
asiohost.drivers = lambda: ["Desk ASIO", "Other ASIO"]
check("a list never says ASIO twice", asiohost.listed(
    {"name": "Desk ASIO", "hostapi": "ASIO"}) == "Desk ASIO"
    and asiohost.listed({"name": "Desk", "hostapi": "ASIO"}) == "Desk, ASIO")
index = asiohost.index_for("Desk ASIO")
check("a board remembers it by name",
      mixer.resolve_device(mixer.device_spec(index)) == index)
check("it is described as what it is",
      mixer.describe_device(index + 1) == "Desk ASIO, outputs 3 and 4")

group = mixer.MixerGroup(bank_devices={1: index, 2: index, 3: index + 1,
                                       4: index})
mic = micinput.MicInput(duck_bus=group.duck_bus,
                        samplerate=group.samplerate, device=index,
                        monitor=True)
mic.channel = "mix"
group.monitor_source = mic
check("it runs at 48 thousand where the driver will",
      group.samplerate == 48000)
check("the microphone opens on the same one stream",
      mic.start() and len(fake.streams) == 1, mic.last_error)
stream = fake.streams[0]
check("the size asked for is the driver's, as a latency",
      abs(stream.wait - 128 / 48000.0) < 1e-9, stream.wait)


def turn(level, frames=64):
    indata = np.full((frames, 4), level, dtype=np.float32)
    outdata = np.zeros((frames, 4), dtype=np.float32)
    stream.callback(indata, outdata, frames, None, None)
    return outdata


for _ in range(8):
    turn(0.1)
heard = turn(0.3)
check("your voice goes out in the SAME pass it came in",
      np.allclose(heard[:, :2], 0.3, atol=1e-5), str(heard[0]))
check("and only out of the pair you listen on",
      np.abs(heard[:, 2:]).max() == 0.0)
stream.active = False
check("a driver that stopped is opened again", len(group.mend()) == 1
      and len(fake.streams) == 2)
old, stream = stream, fake.streams[-1]
for _ in range(8):
    turn(0.1)
check("and the microphone that was on it comes too, not left saying it is on",
      np.allclose(turn(0.2)[:, :2], 0.2, atol=1e-5) and mic.stream.active)
check("nothing is held back behind it", mic._monitor.available == 0)
mic._monitor.write(np.full((600, 2), 0.9, dtype=np.float32))
turn(0.3)
check("anything that did gather is dropped, not kept as delay",
      mic._monitor.available == 0)
ring = mic._monitor
check("with no holes, repeats or drops",
      (ring.holes, ring.inserts, ring.drops, ring.rescues) == (0, 0, 0, 0))
mic.stop()
check("closing the microphone leaves the output running",
      group.is_running and stream.active)
other = asiohost.Port(asiohost.index_for("Other ASIO"), "in", 48000, None)
try:
    other.start()
    said = ""
except asiohost.AsioError as exc:
    said = str(exc)
check("a second driver is refused, and says which has it", "Desk ASIO is already in use" in said, said)
check("a failed ASIO microphone is never swapped for another",
      micinput.alternatives(index) == [])
group.close()
check("the driver is let go of when the last one is done",
      asiohost.hub() is None and not stream.active)

print("\nWhat a driver is called")
long = "A Very Long Interface Name ASIO Driver"
check("a name Steinberg's code cut short is still that driver",
      asiohost._is_it(long[:28] + "...", long)
      and not asiohost._is_it(long[:28] + "...", "Another ASIO Driver"))
check("an odd output on the end is called one output, not two",
      asiohost.label("Odd", 1, "out") == "Odd, outputs 3 and 4"
      and (asiohost.known.update({"Odd": {"in": 0, "out": 3}}) or
           asiohost.label("Odd", 1, "out")) == "Odd, output 3")
asiohost.known.pop("Odd")
odd = asiohost.Hub("Odd")
odd._outs = [types.SimpleNamespace(
    pair=1, channels=2,
    callback=lambda out, *_a: out.__setitem__((slice(None), 1), 0.5))]
three = np.zeros((16, 3), dtype=np.float32)
odd._out(three, 16, None, None)
check("and it gets both sides", np.allclose(three[:, 2], 0.25))

print("\nA driver that takes the app down does it once")
board.save_machine_state(dict(board.machine_state(), asio_opening=True))
speed.forget()
asiohost._library = None
speed.settings()
group = mixer.MixerGroup(bank_devices={b: index for b in range(1, 5)},
                         open_stream=False)
check("the next start does not load it again", not group.mixers[0].start())
check("and says why", "did not come back" in group.mixers[0].last_error,
      group.mixers[0].last_error)
group.close()
speed.save(choice=speed.QUICK)
check("choosing again is how to try again", asiohost.refusal == ""
      and "asio_opening" not in board.machine_state())

print("\nThe window")
app = wx.App()
from dropdeck import speeddialog  # noqa: E402
from dropdeck import ui  # noqa: E402

asiohost.known.clear()
frame = ui.DropDeckFrame()
said = []
frame.announce = lambda text, **_kw: said.append(text)
opened = []


def outputs(index, rate, callback, channels=2):
    opened.append((index, speed.choice()))
    return None, ""


ways = [speed.Way(speed.ORDINARY, "Ordinary", 27.0, True),
        speed.Way(speed.QUICK, "Quick", 17.0, True, card="Desk"),
        speed.Way(speed.QUICKEST, "Quickest", 6.0, True, step=3,
                  card="Desk"),
        speed.Way("asio", "Desk ASIO, 128", 5.0, True, voice=8.0,
                  driver="Desk ASIO", block=128),
        speed.Way("asio", "Desk ASIO, 64", 3.0, False, voice=5.0,
                  driver="Desk ASIO", block=64)]
check("the quickest CLEAN way is the one offered", speed.best(ways) is ways[3])
check("a card is never taken from everybody unasked",
      speed.best(ways[:3]) is ways[1])

window = speeddialog.SpeedDialog(frame, "Desk", 0, 48000, "Ordinary",
                                 said.append)
window._done(ways, "")
check("the cursor lands on it", window.list.GetSelection() == 3)
check("and it is said, with what Enter does",
      "128" in said[-1] and "Enter uses it" in said[-1], said[-1])
check("an ASIO row offers the microphone and the driver's settings",
      window.mic.IsShown() and window.panel.IsShown())
window.list.SetSelection(1)
window._follow()
check("and no other row shows them",
      not window.mic.IsShown() and not window.panel.IsShown())
window.list.SetSelection(3)
window._on_use(None)
check("using it takes the microphone too, since the box was left on",
      window.way is ways[3] and window.with_mic)
window.way = None
window._done([ways[0]], "")
check("a driver that did not answer is named, not left out",
      "Desk ASIO" in window.list.GetString(1), window.list.GetString(1))
window._thread = threading.current_thread()
window._on_use(None)
check("nothing can be used while it is testing", window.way is None)
window._thread = None
window.Destroy()

trial = speeddialog.StillThereDialog(frame, "Desk ASIO")
check("going back is what Enter does",
      trial.GetDefaultItem().GetId() == wx.ID_CANCEL)
ended = []
trial.IsModal = lambda: True
trial.EndModal = ended.append
for _ in range(speeddialog.TRIAL_SECONDS):
    trial._tick(None)
check("and saying nothing goes back by itself", ended == [wx.ID_CANCEL])
trial.Destroy()

answers = []


class Trial:
    def __init__(self, _parent, _what):
        pass

    def __enter__(self):
        return self

    def __exit__(self, *_exc):
        return False

    def ShowModal(self):
        answers.append("asked")
        frame.board.dirty = True
        frame._autosave()
        written.append((os.path.exists(frame.board.path) and "Desk ASIO" in
                        open(frame.board.path, encoding="utf-8").read(),
                        board.machine_state()["speed"]["choice"]))
        return trial_answer


written = []
ui.StillThereDialog = Trial
trouble = ["Bank 2's card is not here"]
frame._open_cards_again = lambda: list(trouble)
frame._took = lambda way: True
frame.mixer.play_cue = lambda *a: None
frame.board.device_name, frame.board.device_hostapi = "Desk", "Windows WASAPI"
speed.save(choice=speed.ORDINARY, own={})
trial_answer = wx.ID_CANCEL
frame._use_way(ways[3], True)
check("not kept: the card, the microphone and the speed all go back",
      (frame.board.device_name, frame.board.mic_device_hostapi,
       speed.choice()) == ("Desk", None, "ordinary"),
      (frame.board.device_name, speed.choice()))
check("and nothing on trial was written, even by the autosave",
      written == [(False, "ordinary")], written)
trial_answer = wx.ID_OK
said.clear()
frame._use_way(ways[3], True)
check("another card's trouble is not a reason to go back",
      speed.choice() == "quick")
check("kept: the board plays and listens through the driver",
      frame.board.device_name == frame.board.mic_device_name == "Desk ASIO"
      and speed.settings()["asio_block"] == 128)
frame._use_way(ways[1], False)
check("a Windows way after it goes back to Windows' own card",
      frame.board.device_name is None and speed.choice() == "quick")
check("and Quick needs no trial, because nothing can go silent",
      answers == ["asked", "asked"])
frame._use_way(ways[2], False)
check("a card taken alone is remembered by its name",
      speed.settings()["own"] == {"Desk": 3} and len(answers) == 3)

frame._trial = speed.settings(), {"device_name": "Before"}
frame.board.device_name = "Being tried"
frame._end_trial()
check("closing in the middle of a trial puts it back",
      frame.board.device_name == "Before" and frame._trial is None)
del frame._took
frame.mixer.primary.stream = None
check("a card that did not open was not taken",
      not frame._took(ways[0]) and not frame._took(ways[3]))

frame.mixer.playing_slots = lambda: [80]
said.clear()
frame._on_quicker_sound()
check("the test never cuts off something playing",
      "Something is playing" in said[0], said)
frame.sending = lambda: True
said.clear()
frame._on_quicker_sound()
check("a show going out is never interrupted by the test",
      said and "going to another program" in said[0], said)
frame.sending = lambda: False
frame._mic_open = lambda: True
said.clear()
frame._on_quicker_sound()
check("nor an open microphone", "Turn the microphone off" in said[0], said)
item = frame.GetMenuBar().FindItemById(ui.ID_SPEED)
check("it is on the File menu", item is not None
      and item.GetItemLabelText() == "Quicker sound...")
check("the help says where", "Quicker sound" in C.KEYBOARD_HELP)
frame.stop_background_work()
frame.Destroy()
app.Yield()

failed = [n for n, ok in CHECKS if not ok]
print()
print("%d/%d checks passed" % (len(CHECKS) - len(failed), len(CHECKS)))
if failed:
    for n in failed:
        print("  FAILED: " + n)
    sys.exit(1)
