"""ASIO: the driver that came with the interface, one stream for all of it.

ASIO is a trademark and software of Steinberg Media Technologies GmbH. The
driver interface used here is PortAudio's, in the second library that
sounddevice ships and has always been inside this app's download, unused.

Three things about ASIO shape everything below, and none of them is true of
Windows' own audio:

* **Loading that library loads every ASIO driver on the machine**, one after
  another, to ask what it is. A driver for an interface that is unplugged can
  put up a window of its own or take the program down with it. So nothing
  here is touched until somebody chooses ASIO: `drivers` reads the names out
  of the registry and loads nothing, `probe` does the loading in a separate
  process that can be lost, and `guarded` remembers across a crash that ASIO
  is what was being opened.

* **One driver, one stream.** The first program part to open it owns it. So
  there is one `Hub`, it opens every channel once, and outputs and the
  microphone take pairs of channels off it. That is also the best thing about
  it: starting the microphone in the middle of a show opens nothing and
  interrupts nothing.

* **In and out are the same clock and the same callback.** The microphone's
  block is delivered first and the outputs are asked for theirs straight
  after, so a monitored voice goes in and comes out in one pass with nothing
  held back. `clock_token` is how micinput._Ring knows it is in that case.

An ASIO output is a device index like any other to the rest of the app, only
a very large one: BASE, the driver's place in the registry, and the pair.
"""
from __future__ import annotations

import ctypes
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import time

import numpy as np

HOSTAPI = "ASIO"
REGISTRY = r"SOFTWARE\ASIO"
BASE = 1_000_000
_PER_DRIVER = 1_000
#: Most channels taken each way. Eight pairs is more desk than a soundboard
#: has banks for, and every one is converted on every callback.
MOST_CHANNELS = 16

#: What `asio_block` may be, in frames. None is the driver's own choice.
BLOCKS = (None, 512, 256, 128, 64)

_here = threading.local()


class AsioError(OSError):
    """ASIO would not do that. ``str`` is fit to be read out."""


def clock_token():
    """Which hub's callback this thread is inside, or None for neither."""
    return getattr(_here, "token", None)


# ------------------------------------------------------------ the registry --
def drivers():
    """The ASIO drivers installed, by name. Loads nothing. Never raises."""
    try:
        import winreg
        found = []
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, REGISTRY) as key:
            for at in range(winreg.QueryInfoKey(key)[0]):
                name = winreg.EnumKey(key, at)
                try:
                    with winreg.OpenKey(key, name) as entry:
                        if winreg.QueryValueEx(entry, "CLSID")[0]:
                            found.append(_described(winreg, entry) or name)
                except OSError:
                    continue
        return sorted(set(found), key=str.lower)
    except Exception:
        return []


def _described(winreg, entry):
    """The name Steinberg's own code shows for a driver, which need not be
    the name it is registered under."""
    try:
        said = winreg.QueryValueEx(entry, "Description")[0]
        return said.strip() if isinstance(said, str) else ""
    except OSError:
        return ""


def _is_it(listed_as, driver):
    """PortAudio's name for a driver against ours. Steinberg's code cuts one
    of 32 characters or more to 28 and three dots."""
    return listed_as == driver or (
        len(driver) > 31 and listed_as.endswith("...")
        and driver.startswith(listed_as[:-3]))


def is_asio(index):
    return isinstance(index, int) and index >= BASE


def index_for(driver, pair=0):
    names = drivers()
    if driver not in names:
        return None
    return BASE + names.index(driver) * _PER_DRIVER + int(pair)


def parts(index):
    """(driver, pair) for an index, or (None, 0) when it is not there."""
    if not is_asio(index):
        return None, 0
    names = drivers()
    at, pair = divmod(index - BASE, _PER_DRIVER)
    return (names[at], pair) if at < len(names) else (None, 0)


#: What each driver was found to have when it was last loaded: name to
#: {"in": n, "out": n}. Filled by a probe or an opening, and kept with this
#: computer's own settings so a list can show the pairs without loading
#: anything. See speed.save.
known = {}


def label(driver, pair, way):
    """``Focusrite USB ASIO`` or ``Focusrite USB ASIO, outputs 3 and 4``.
    The first pair is the plain name, so it is the same before and after the
    driver has been asked how many it has."""
    if not pair:
        return driver
    have = known.get(driver)
    if have and have.get(way) == pair * 2 + 1:
        return "%s, %s %d" % (driver, "output" if way == "out" else "input",
                              pair * 2 + 1)
    return "%s, %s %d and %d" % (driver, "outputs" if way == "out"
                                 else "inputs", pair * 2 + 1, pair * 2 + 2)


def devices(way):
    """What a picker shows, in the shape of mixer.output_devices.

    Only a driver that has answered here, in Quicker sound. Every one ever
    installed was four lines on Tony's computer, three of them for interfaces
    that were not plugged in.
    """
    found = []
    for driver in drivers():
        have = known.get(driver)
        count = min(MOST_CHANNELS, int(have[way])) if have else 0
        for pair in range((count + 1) // 2):
            found.append({"index": index_for(driver, pair),
                          "name": label(driver, pair, way),
                          "hostapi": HOSTAPI, "channels": 2,
                          "samplerate": 48000})
    return found


def listed(dev, shape="%s, %s"):
    """A device in a list: its name and the way in. A driver called
    "Focusrite USB ASIO" has already said the second."""
    if dev["hostapi"] == HOSTAPI and "asio" in dev["name"].lower():
        return dev["name"]
    return shape % (dev["name"], dev["hostapi"])


def describe(index, way="out"):
    driver, pair = parts(index)
    if driver is None:
        return "unknown device"
    name = label(driver, pair, way)
    return name if "asio" in name.lower() else "%s (ASIO)" % name


# ------------------------------------------------------------- the library --
_library = None
#: Why no driver may be loaded at all, or "". Set by speed.py when the last
#: run never came back from one, so a driver that takes the app down at the
#: start does it once and not at every start.
refusal = ""
#: Called with True before a driver is loaded or opened and False after. See
#: speed._guard.
guard = None
_library_lock = threading.Lock()


def library():
    """A second sounddevice, over the PortAudio that has ASIO in it.

    A separate copy of the module and a separate DLL, so the one everything
    else uses never loads an ASIO driver and is not disturbed by this one.
    LOADS EVERY DRIVER. Call it from the window's thread: ASIO drivers are
    apartment threaded and expect to be used where they were made.
    """
    global _library
    with _library_lock:
        if refusal:
            raise AsioError(refusal)
        if _library is not None:
            return _library
        spec = importlib.util.find_spec("sounddevice")
        module = importlib.util.module_from_spec(spec)
        before = os.environ.get("SD_ENABLE_ASIO")
        os.environ["SD_ENABLE_ASIO"] = "1"
        if guard is not None:
            guard(True)
        try:
            spec.loader.exec_module(module)
        finally:
            if guard is not None:
                guard(False)
            if before is None:
                os.environ.pop("SD_ENABLE_ASIO", None)
            else:
                os.environ["SD_ENABLE_ASIO"] = before
        if not str(module._libname).endswith("-asio.dll"):
            raise AsioError("this copy has no ASIO support in it")
        _library = module
        return module


def _find(sd, driver, again=True):
    """The library's own index for a driver, or None.

    The drivers are asked once, when the library loads, so an interface
    switched on since is not there. With nothing open they are asked again.
    """
    for at, api in enumerate(sd.query_hostapis()):
        if api["name"] == HOSTAPI:
            for index in api["devices"]:
                if _is_it(sd.query_devices(index)["name"], driver):
                    return index
    if again and _hub is None:
        if guard is not None:
            guard(True)
        try:
            sd._terminate()
            sd._initialize()
        finally:
            if guard is not None:
                guard(False)
        return _find(sd, driver, again=False)
    return None


def look(sd=None):
    """Every driver that would load: name to channels and rates."""
    sd = sd or library()
    found = {}
    for api in sd.query_hostapis():
        if api["name"] != HOSTAPI:
            continue
        for index in api["devices"]:
            info = sd.query_devices(index)
            name = next((ours for ours in drivers()
                         if _is_it(info["name"], ours)), info["name"])
            found[name] = {"in": int(info["max_input_channels"]),
                           "out": int(info["max_output_channels"]),
                           "rate": int(info["default_samplerate"])}
    return found


PROBE_FLAG = "--asio-probe"
TIMING_FLAG = "--asio-timing"


def probe(timing=False, timeout=30.0, stop=None):
    """`look`, in a process of its own. (drivers found, "") or ({}, why).

    A driver that hangs or crashes takes that process with it and not the
    show. With ``timing`` each driver is also opened at a few sizes and
    timed. What was learnt before a driver went wrong is kept, because the
    answer is written after every step. Blocks for as long as the drivers
    take, so call it off the window's thread. ``stop`` is an Event that ends
    it early.
    """
    folder = tempfile.mkdtemp(prefix="dropdeck-asio-")
    answer = os.path.join(folder, "found.json")
    why = ""
    try:
        if getattr(sys, "frozen", False):
            command = [sys.executable]
        else:
            root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
            command = [sys.executable, os.path.join(root, "main.py")]
        command += [PROBE_FLAG, answer] + ([TIMING_FLAG] if timing else [])
        child = subprocess.Popen(command, creationflags=0x08000000,
                                 stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL)
        until = time.monotonic() + timeout
        while child.poll() is None:
            if time.monotonic() > until or (stop is not None
                                            and stop.is_set()):
                child.kill()
                child.wait(5)
                why = "a driver never answered"
                break
            time.sleep(0.05)
        else:
            if child.returncode:
                why = "a driver stopped the check"
        found = {}
        if os.path.exists(answer):
            with open(answer, encoding="utf-8") as handle:
                found = json.load(handle)
        drivers_found = found.get("drivers") or {}
        known.update({name: {"in": has["in"], "out": has["out"]}
                      for name, has in drivers_found.items()})
        return drivers_found, why or found.get("error") or ""
    except Exception:
        return {}, why or "the drivers could not be asked"
    finally:
        for name in (answer, answer + ".tmp"):
            try:
                os.remove(name)
            except OSError:
                pass
        try:
            os.rmdir(folder)
        except OSError:
            pass


def probe_main(answer, timing=False):
    """The other end of `probe`. Returns an exit code."""
    found = {}

    def write():
        with open(answer + ".tmp", "w", encoding="utf-8") as handle:
            json.dump(found, handle)
        os.replace(answer + ".tmp", answer)

    try:
        found["drivers"] = look()
        write()
        if timing:
            for driver, has in found["drivers"].items():
                has["timed"] = []
                for size in TIMED_BLOCKS:
                    try:
                        has["timed"].append(_time(driver, has, size))
                    except Exception as exc:
                        has["error"] = str(exc)
                    write()
    except Exception as exc:
        found["error"] = str(exc)
        write()
    return 0


#: The sizes a driver is timed at. Its own first, in case it takes no other.
TIMED_BLOCKS = (None, 128, 64)


def _time(driver, has, size, seconds=0.8):
    """One driver at one size, playing silence. A dict for `probe`."""
    global block
    block = size
    seen = []

    def silent(_outdata, frames, _when, _status):
        seen.append((time.perf_counter(), frames))

    index = index_for(driver)
    port = Port(index, "out" if has["out"] else "in", rate_for(driver),
                silent)
    port.start()
    try:
        time.sleep(seconds)
        held = port.hub
        frames = held.last_frames
        spent = seen[-1][0] - seen[0][0] if len(seen) > 2 else 0.0
        asked = sum(count for _when, count in seen[1:])
        pace = asked / spent / held.samplerate if spent else 0.0
        return {"block": size, "frames": frames, "rate": held.samplerate,
                "out": held.latency("out") if has["out"] else 0.0,
                "in": held.latency("in") if has["in"] else 0.0,
                "clean": bool(0.93 < pace < 1.07 and held.missed <= 1)}
    finally:
        port.close()


# ------------------------------------------------------------------- hub ----
#: Frames a block, or None for the driver's own. Set by speed.py.
block = 128


class Hub:
    """The one ASIO stream, and what is plugged into it."""

    def __init__(self, driver):
        self.driver = driver
        self.stream = None
        self.samplerate = 0
        self.inputs = self.outputs = 0
        self.last_frames = 0
        self.missed = 0
        self.error = None
        self._outs = ()
        self._ins = ()
        self._scratch = np.zeros((0, 2), dtype=np.float32)

    # The two tuples are replaced whole and never edited, so the callback
    # needs no lock: it sees the old set or the new one.
    def add(self, port):
        if port.way == "in":
            self._ins += (port,)
        else:
            self._outs += (port,)

    def remove(self, port):
        self._ins = tuple(p for p in self._ins if p is not port)
        self._outs = tuple(p for p in self._outs if p is not port)

    def take_from(self, dead):
        """Everybody on a stream that stopped, moved to this one."""
        for port in list(dead._ins) + list(dead._outs):
            have = self.inputs if port.way == "in" else self.outputs
            dead.remove(port)
            if (dead.driver == self.driver and port.pair * 2 < have
                    and port.samplerate == self.samplerate):
                port.hub = self
                self.add(port)

    @property
    def empty(self):
        return not self._ins and not self._outs

    def open(self, rate=None):
        sd = library()
        index = _find(sd, self.driver)
        if index is None:
            raise AsioError("%s is not answering. Check the interface is on "
                            "and plugged in" % self.driver)
        info = sd.query_devices(index)
        self.inputs = min(MOST_CHANNELS, int(info["max_input_channels"]))
        self.outputs = min(MOST_CHANNELS, int(info["max_output_channels"]))
        known[self.driver] = {"in": int(info["max_input_channels"]),
                              "out": int(info["max_output_channels"]),
                              "rate": int(info["default_samplerate"])}
        self.samplerate = int(rate or rate_for(self.driver))
        # The size goes in as a latency, which is what makes PortAudio give
        # the DRIVER that size. As a block size it would only cut a big
        # driver buffer into small pieces and hand them over in a bunch.
        wait = (block / float(self.samplerate)) if block else "low"
        common = dict(samplerate=self.samplerate, dtype="float32",
                      blocksize=0, latency=wait)
        if self.inputs and self.outputs:
            self.stream = sd.Stream(device=(index, index),
                                    channels=(self.inputs, self.outputs),
                                    callback=self._both, **common)
        elif self.outputs:
            self.stream = sd.OutputStream(device=index,
                                          channels=self.outputs,
                                          callback=self._out, **common)
        else:
            self.stream = sd.InputStream(device=index, channels=self.inputs,
                                         callback=self._in, **common)
        try:
            self.stream.start()
        except Exception:
            self.close()
            raise

    def close(self):
        stream, self.stream = self.stream, None
        if stream is not None:
            for step in (stream.stop, stream.close):
                try:
                    step()
                except Exception:
                    pass

    @property
    def active(self):
        try:
            return self.stream is not None and bool(self.stream.active)
        except Exception:
            return False

    def latency(self, way):
        """What the DRIVER says, converters and all, in seconds."""
        try:
            said = self.stream.latency
        except Exception:
            return 0.0
        if isinstance(said, (tuple, list)):
            return float(said[0] if way == "in" else said[1])
        return float(said)

    def _both(self, indata, outdata, frames, when, status):
        self._turn(indata, outdata, frames, status)

    def _out(self, outdata, frames, when, status):
        self._turn(None, outdata, frames, status)

    def _in(self, indata, frames, when, status):
        self._turn(indata, None, frames, status)

    def _turn(self, indata, outdata, frames, status):
        """One buffer: in first, then out. Never raises, because a raise
        here stops the driver and every port with it."""
        self.last_frames = frames
        if status:
            self.missed += 1
        _here.token = self
        try:
            if indata is not None:
                for port in self._ins:
                    at = port.pair * 2
                    try:
                        port.callback(indata[:, at:at + port.channels],
                                      frames, None, status)
                    except Exception as exc:
                        self.error = str(exc)
            if outdata is not None:
                outdata.fill(0.0)
                if len(self._scratch) < frames:
                    self._scratch = np.zeros((frames, 2), dtype=np.float32)
                piece = self._scratch[:frames]
                for port in self._outs:
                    piece.fill(0.0)
                    at = port.pair * 2
                    try:
                        port.callback(piece, frames, None, status)
                        room = outdata[:, at:at + 2]
                        # The odd one on the end takes both sides.
                        room += (piece if room.shape[1] == 2 else
                                 piece.mean(axis=1, keepdims=True))
                    except Exception as exc:
                        self.error = str(exc)
        finally:
            _here.token = None


_hub = None


def hub():
    """The hub that is open, or None."""
    return _hub


def rate_for(driver):
    """48 thousand where the driver takes it, since that is what every
    stream and picture here runs at, and its own choice where it does not.
    An open hub answers for itself: one driver has one rate."""
    if _hub is not None and _hub.driver == driver and _hub.samplerate:
        return _hub.samplerate
    sd = library()
    index = _find(sd, driver)
    if index is None:
        return 48000
    info = sd.query_devices(index)
    out = int(info["max_output_channels"]) > 0
    check = sd.check_output_settings if out else sd.check_input_settings
    try:
        check(device=index, samplerate=48000, channels=1, dtype="float32")
        return 48000
    except Exception:
        return int(info["default_samplerate"])


class Port:
    """One pair of one driver's channels, shaped like a sounddevice stream."""

    def __init__(self, index, way, samplerate, callback, channels=2):
        self.driver, self.pair = parts(index)
        self.way = way
        self.samplerate = int(samplerate)
        self.channels = int(channels)
        self.callback = callback
        self.hub = None

    def start(self):
        global _hub
        if self.driver is None:
            raise AsioError("that ASIO driver is no longer installed")
        dead = None
        if _hub is not None and not _hub.active:
            # Unplugged, or stopped by its own control panel. Whoever else
            # was on it comes too, below: a microphone left behind said it
            # was on and carried nothing.
            dead, _hub = _hub, None
            dead.close()
        if _hub is not None and _hub.driver != self.driver:
            raise AsioError("%s is already in use, and only one ASIO driver "
                            "can run at a time" % _hub.driver)
        if _hub is None:
            made = Hub(self.driver)
            if guard is not None:
                guard(True)
            try:
                made.open(self.samplerate)
            except Exception:
                _hub = dead          # still theirs, for the next try
                raise
            finally:
                if guard is not None:
                    guard(False)
            _hub = made
            if dead is not None:
                made.take_from(dead)
        have = _hub.inputs if self.way == "in" else _hub.outputs
        try:
            if self.pair * 2 >= have:
                raise AsioError("%s has no such %s" % (
                    self.driver, "input" if self.way == "in" else "output"))
            if self.samplerate != _hub.samplerate:
                raise AsioError("%s is running at %d"
                                % (self.driver, _hub.samplerate))
        except AsioError:
            _let_go()
            raise
        self.channels = min(self.channels, have - self.pair * 2)
        self.hub = _hub
        _hub.add(self)

    def stop(self):
        held, self.hub = self.hub, None
        if held is not None:
            held.remove(self)
            _let_go()

    abort = stop

    def close(self):
        self.stop()

    @property
    def active(self):
        return self.hub is not None and self.hub.active

    @property
    def latency(self):
        return self.hub.latency(self.way) if self.hub is not None else 0.0


def _let_go():
    """Close the driver once nothing is using it, so another program can."""
    global _hub
    if _hub is not None and _hub.empty:
        _hub.close()
        _hub = None


def show_panel(driver, window):
    """The driver's own settings window. False when it has none.

    Theirs, not ours, and often one a screen reader cannot read, which is
    why the buffer size is also a setting here.
    """
    sd = library()
    index = _find(sd, driver)
    if index is None:
        return False
    dll = ctypes.CDLL(sd._libname)
    dll.PaAsio_ShowControlPanel.argtypes = [ctypes.c_int, ctypes.c_void_p]
    return dll.PaAsio_ShowControlPanel(index, window) == 0
