"""How quick the sound is, on this computer, and opening cards that way.

Kevin Reeves, 31 December 2026: "are there steps I can take to lower the
latency on my machine so that I can try and hear what is going out on the air
a little bit snappier?"

One setting, three words:

* **Ordinary** is what this app always did: PortAudio, shared, about 22 ms.
* **Quick** stays shared, so the screen reader keeps the card. It keeps less
  in hand (fastaudio.FastOutput), takes the smallest step the card's driver
  allows, and shortens the waits behind the microphone, the monitor and the
  send.
* **Quickest** is Quick, and a card the user has said yes to is taken for
  this app alone. **Nothing else can use that card then, the screen reader
  included**, so it is by name, never by default, and never the card Windows
  itself is using (`may_own`).

ASIO is not a fourth word. It is a card like any other in the lists
(asiohost), with one number of its own, `asio_block`.

**All of it belongs to this computer and none of it to a board.** Boards are
sent to people, and a board that took somebody's only sound card away from
their screen reader would leave them with a silent machine. It is kept in
board.MACHINE_FILE. A way in that fails is never an error: the card is opened
the ordinary way and `why` says so once.

No wx in here.
"""
from __future__ import annotations

import time

import numpy as np
import sounddevice as sd

from . import asiohost, fastaudio, routing
from . import constants as C

ORDINARY, QUICK, QUICKEST = "ordinary", "quick", "quickest"
CHOICES = (ORDINARY, QUICK, QUICKEST)
ALONE = fastaudio.EXCLUSIVE
WASAPI = "Windows WASAPI"

#: What is tried when a card is taken for this app alone, in milliseconds.
#: The first that `prove` believes is remembered with the card.
OWN_STEPS_MS = (3, 5, 10)

_state = None


def _fresh():
    return {"choice": ORDINARY, "asio_block": 128, "own": {}, "asio": {}}


def _read(kept):
    """The kept entry, each part believed only if it makes sense."""
    state = _fresh()
    if not isinstance(kept, dict):
        return state
    if kept.get("choice") in CHOICES:
        state["choice"] = kept["choice"]
    if "asio_block" in kept and kept["asio_block"] in asiohost.BLOCKS:
        state["asio_block"] = kept["asio_block"]
    for name, ms in _pairs(kept.get("own")):
        if ms in OWN_STEPS_MS:
            state["own"][name] = int(ms)
    for name, has in _pairs(kept.get("asio")):
        try:
            state["asio"][name] = {"in": int(has.get("in") or 0),
                                   "out": int(has.get("out") or 0)}
        except (AttributeError, TypeError, ValueError):
            continue
    return state


def _pairs(kept):
    return [(str(name), value) for name, value in kept.items()] \
        if isinstance(kept, dict) else []


def _settings():
    """This computer's choices, read once. Never raises: the first sound
    card is opened by asking this."""
    global _state
    if _state is None:
        from . import board
        try:
            whole = board.machine_state()
            state = _read(whole.get("speed"))
        except Exception:
            whole, state = {}, _fresh()
        _state = state
        # Written before an ASIO driver is touched and taken away after, so
        # finding it here means the last run never came back from one.
        stuck = whole.get("asio_opening")
        if stuck:
            asiohost.refusal = (
                "the last time Drop Deck opened an ASIO driver it did not "
                "come back, so ASIO has been left alone. Choose it again in "
                "Quicker sound to try once more")
        asiohost.block = _state["asio_block"]
        asiohost.known.update(_state["asio"])
        asiohost.guard = _guard
    return _state


def forget():
    """Read the file again next time. For the tests."""
    global _state
    _state = None
    asiohost.known.clear()
    asiohost.refusal = ""


def _guard(opening):
    from . import board
    whole = board.machine_state()
    if opening:
        whole["asio_opening"] = True
    elif whole.pop("asio_opening", None) is None:
        return
    board.save_machine_state(whole)


def save(write=True, **changes):
    """Change some of it and write it down. True when it landed.

    ``write`` False is a way on trial: in force now, and gone if the app is
    closed, ended or falls over before somebody has said to keep it.
    """
    state = _settings()
    state.update(changes)
    asiohost.block = state["asio_block"]
    if "asio" in changes:
        asiohost.known.clear()
        asiohost.known.update(state["asio"])
    asiohost.refusal = ""
    if not write:
        return True
    from . import board
    whole = board.machine_state()
    whole["speed"] = dict(state)
    whole.pop("asio_opening", None)
    return board.save_machine_state(whole)


def settings():
    """A copy, for putting things back."""
    state = _settings()
    return {"choice": state["choice"], "asio_block": state["asio_block"],
            "own": dict(state["own"]), "asio": dict(state["asio"])}


def choice():
    return _settings()["choice"]


def quick():
    """Is anything but Ordinary chosen. What the shorter waits ask."""
    return choice() != ORDINARY


# ----------------------------------------------------------- which card -----
def wasapi_card(index, way="output"):
    """(name, which of that name) for a WASAPI index, or None for any other.

    Two identical interfaces have one name between them, and Windows and
    PortAudio list them in the same order.
    """
    try:
        apis = [api["name"] for api in sd.query_hostapis()]
        info = sd.query_devices(index)
        if apis[info["hostapi"]] != WASAPI:
            return None
        same = 0
        for other in range(index):
            try:
                dev = sd.query_devices(other)
            except Exception:
                continue
            if (dev["hostapi"] == info["hostapi"]
                    and dev["name"] == info["name"]
                    and dev["max_%s_channels" % way] > 0):
                same += 1
        return info["name"], same
    except Exception:
        return None


def default_card():
    """What Windows itself plays through, by name, or ""."""
    try:
        for api in sd.query_hostapis():
            if api["name"] == WASAPI:
                return sd.query_devices(api["default_output_device"])["name"]
    except Exception:
        pass
    return ""


def may_own(name):
    """May this card be taken for this app alone. Never Windows' own, and
    never when Windows will not say which that is."""
    usual = default_card()
    return bool(name and usual) and not routing.same_device(name, usual)


# ------------------------------------------------------------- opening ------
def output(index, samplerate, callback, channels=2):
    """A STARTED stream and "", or None and why it has to be the ordinary way.

    None and "" is simply Ordinary. An ASIO card has no ordinary way, so one
    that will not open raises, and the caller treats it as a card that is not
    there.
    """
    _settings()
    if asiohost.is_asio(index):
        port = asiohost.Port(index, "out", samplerate, callback, channels)
        port.start()
        return port, ""
    if not quick() or index is None:
        return None, ""
    card = wasapi_card(index)
    if card is None:
        return None, "that way into the card has no quicker one"
    name, nth = card
    if routing.is_cable(name):
        # Nobody listens to a cable, so there is nothing to gain, and a small
        # step broke up on Tony's (31 December 2026): what is at the far end
        # is a call or a show.
        return None, ""
    why = ""
    own = _settings()["own"].get(name)
    if choice() == QUICKEST and own and may_own(name):
        try:
            return _begin(name, nth, samplerate, callback, channels,
                          fastaudio.EXCLUSIVE,
                          int(samplerate * own / 1000)), ""
        except Exception as exc:
            why = "it could not be had to itself: %s" % exc
    try:
        return _begin(name, nth, samplerate, callback, channels), why
    except Exception as exc:
        return None, str(exc)


def _begin(name, nth, samplerate, callback, channels=2,
           mode=fastaudio.SHARED, step=None):
    stream = fastaudio.FastOutput(name, samplerate, callback, channels,
                                  mode=mode, step=step, nth=nth)
    try:
        stream.start()
        stream.prove()
    except Exception:
        stream.close()
        raise
    return stream


def input(index, samplerate, channels, callback):
    """A stream NOT yet started, or None for the ordinary way.

    Always shared: a microphone taken for one program is a call that goes
    quiet with nothing to say why. ASIO is the quicker way in for a voice.
    """
    _settings()
    if asiohost.is_asio(index):
        return asiohost.Port(index, "in", samplerate, callback, channels)
    if not quick() or index is None:
        return None
    card = wasapi_card(index, "input")
    if card is None:
        return None
    return fastaudio.FastInput(card[0], samplerate, callback, channels,
                               nth=card[1])


def is_quick_stream(stream):
    return isinstance(stream, (fastaudio.FastOutput, fastaudio.FastInput,
                               asiohost.Port))


def delay_of(stream, frames, samplerate):
    """Seconds from a key to its sound, near enough to say "about".

    What waits behind the callback, and half a block, because a key lands
    somewhere in the middle of one. PortAudio leaves out the ten
    milliseconds Windows' own mixer holds and our streams count it, so it is
    added here, or Ordinary reads as the quicker of the two. Measured on
    Tony's Realtek from the press to the card: 48 ms ordinary, 42 quick.
    What the card's own hardware adds is in neither.
    """
    try:
        said = stream.latency
        if isinstance(said, (tuple, list)):
            said = said[-1]
        mixed = 0.0 if is_quick_stream(stream) else C.WINDOWS_MIXER_SECONDS
        return float(said) + mixed + frames / 2.0 / float(samplerate)
    except Exception:
        return 0.0


# ------------------------------------------------------------- trying -------
class Way:
    """One way to play, tried and timed, as a row somebody can choose."""

    def __init__(self, key, name, ms=None, clean=False, why="", voice=None,
                 driver="", block=None, step=None, card=""):
        self.key = key
        self.name = name
        self.ms = ms
        #: Your own voice, there and back, where it was measured with it.
        self.voice = voice
        self.clean = clean
        self.why = why
        self.driver = driver
        self.block = block
        self.step = step
        self.card = card

    @property
    def works(self):
        return self.ms is not None and self.clean

    def said(self):
        if self.ms is None:
            return "%s: not available, %s" % (self.name, self.why)
        text = "%s: about %d milliseconds" % (self.name, round(self.ms))
        if self.voice is not None:
            text += ", your own voice %d" % round(self.voice)
        return text if self.clean else text + ", but it broke up: " + (
            self.why or "not steady")


def _load(outdata, frames, _when, _status):
    """Silence that costs about what a busy board does."""
    piece = np.zeros((frames, 2), dtype=np.float32)
    for _ in range(12):
        piece += np.linspace(0.0, 1.0, frames, dtype=np.float32)[:, None]
    outdata.fill(0.0)


def _time(make, seconds):
    """(milliseconds, missed) for one started stream, closed afterwards."""
    sizes = []

    def callback(outdata, frames, when, status):
        sizes.append(frames)
        _load(outdata, frames, when, status)

    stream = make(callback)
    try:
        time.sleep(seconds * 0.4)
        before = getattr(stream, "missed", 0)
        time.sleep(seconds * 0.6)
        if not stream.active:
            raise fastaudio.FastAudioError(
                getattr(stream, "error", None) or "the card stopped")
        frames = int(np.median(sizes)) if sizes else 0
        return (delay_of(stream, frames, stream.samplerate) * 1000.0,
                getattr(stream, "missed", 0) - before)
    finally:
        stream.close()


def try_windows(index, samplerate, seconds=1.5, stop=None):
    """Every Windows way into one card, each opened, timed and closed.

    Blocks for a few seconds, so it belongs on a thread with an apartment
    (cabletest._Apartment). Nothing may be holding the card. ``stop`` is an
    Event that ends it early.
    """
    found = []

    def stopped():
        return stop is not None and stop.is_set()

    def ordinary(callback):
        stream = sd.OutputStream(device=index, samplerate=samplerate,
                                 channels=2, dtype="float32",
                                 blocksize=C.OUTPUT_BLOCKSIZE,
                                 callback=callback)
        stream.start()
        return stream

    way = Way(ORDINARY, "Ordinary, shared with everything")
    try:
        way.ms, _missed = _time(ordinary, seconds)
        way.clean = True
    except Exception as exc:
        way.why = str(exc)
    found.append(way)

    card = wasapi_card(index) if index is not None else None
    if card is None:
        found.append(Way(QUICK, "Quick, still shared",
                         why="this card is not going through WASAPI"))
        return found
    name, nth = card

    if stopped() or routing.is_cable(name):
        return found
    way = Way(QUICK, "Quick, still shared with everything", card=name)
    try:
        way.ms, missed = _time(
            lambda cb: _begin(name, nth, samplerate, cb), seconds)
        way.clean = missed <= 1
        way.why = "" if way.clean else "%d gaps" % missed
    except Exception as exc:
        way.why = str(exc)
    found.append(way)

    way = Way(QUICKEST, "Quickest, this card for Drop Deck alone", card=name)
    found.append(way)
    if not may_own(name):
        way.why = ("Windows plays everything else through this card, your "
                   "screen reader too")
        return found
    for ms in OWN_STEPS_MS:
        if stopped():
            break
        try:
            way.ms, missed = _time(
                lambda cb, ms=ms: _begin(
                    name, nth, samplerate, cb, mode=fastaudio.EXCLUSIVE,
                    step=int(samplerate * ms / 1000)), seconds)
        except Exception as exc:
            way.why = str(exc)
            continue
        way.step = ms
        way.clean = missed <= 1
        way.why = "" if way.clean else "%d gaps" % missed
        if way.clean:
            break
    return found


def try_asio(stop=None):
    """Every ASIO driver that answers, timed in a process of its own.
    (ways, why there are none). Blocks, like try_windows."""
    if not asiohost.drivers():
        return [], ""
    found, why = asiohost.probe(timing=True, stop=stop)
    ways = []
    for driver, has in sorted(found.items(), key=lambda kv: kv[0].lower()):
        seen = set()
        for timed in has.get("timed", ()):
            if not has.get("out") or timed["frames"] in seen:
                continue
            seen.add(timed["frames"])
            block = 1000.0 * timed["frames"] / max(1, timed["rate"])
            ways.append(Way(
                "asio", "%s, %d samples at a time" % (
                    asiohost.describe(asiohost.index_for(driver)),
                    timed["frames"]),
                ms=timed["out"] * 1000.0 + block / 2.0,
                voice=((timed["out"] + timed["in"]) * 1000.0
                       if has.get("in") else None),
                clean=timed["clean"], why="not steady at that size",
                driver=driver, block=timed["block"]))
    return ways, why


def best(ways):
    """The quickest that was clean, or None. Never the one that takes a card
    from everybody: that is only ever chosen by hand."""
    good = [way for way in ways if way.works and way.key != QUICKEST]
    return min(good, key=lambda way: way.ms) if good else None
