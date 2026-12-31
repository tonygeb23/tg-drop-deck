"""TG Drop Deck, an accessible soundboard for podcasts, radio and live shows.

    python main.py
    python main.py --selftest --selftest-out report.txt
"""

import ctypes
import sys


def _make_dpi_aware():
    """Tell Windows this app draws its own pixels. Must run before wx loads.

    Without it Windows treats the app as a 96-DPI program, renders it into a
    small bitmap and stretches that bitmap up to the display scale. Everything
    still works and every glyph in the window is blurry.

    That matters more here than in most apps. A display scale above 100% is
    itself an accessibility setting - it is what a low-vision user sets when
    text is too small - so the people most likely to be running at 150% or 200%
    are exactly the people who can least afford softened text.

    Two things about the calls, both of which were wrong in the first version
    and both of which fail *quietly*:

    SetProcessDpiAwarenessContext takes a pointer-sized handle. Passing the
    bare int -4 marshals it as 32 bits, and the call returns 0 with
    ERROR_INVALID_PARAMETER. Wrapping it in c_void_p is what makes it work, and
    the difference is real: without it the app fell through to per-monitor v1,
    which does not scale the title bar and menu bar and does not rescale
    dialogs when the window moves to a monitor at a different scale.

    And shcore.SetProcessDpiAwareness returns S_OK, which is 0 - so testing it
    for truthiness reads success as failure and runs the next fallback anyway.
    """
    u32 = ctypes.windll.user32
    try:
        u32.SetProcessDpiAwarenessContext.argtypes = [ctypes.c_void_p]
        u32.SetProcessDpiAwarenessContext.restype = ctypes.c_bool
        # -4 is DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2.
        if u32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4)):
            return
    except Exception:
        pass
    try:
        if ctypes.windll.shcore.SetProcessDpiAwareness(2) == 0:   # S_OK
            return
    except Exception:
        pass
    try:
        u32.SetProcessDPIAware()
    except Exception:
        pass

def _set_taskbar_identity():
    """Give Windows an explicit AppUserModelID.

    The taskbar groups windows by it, and it defaults to the host executable -
    so running from source showed the Python icon on the taskbar however good
    the window icon was.
    """
    try:
        ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID(
            "TGStudios.TGDropDeck.2")
    except Exception:
        pass


if sys.platform == "win32":
    _make_dpi_aware()
    _set_taskbar_identity()

import wx  # noqa: E402

from dropdeck import constants as C                    # noqa: E402
from dropdeck.singleinstance import SingleInstance     # noqa: E402
from dropdeck.ui import DropDeckFrame                  # noqa: E402

#: Must never change. It names the mutex and the window tag, so a new build has
#: to recognise a copy of an older build already running.
INSTANCE_SLUG = "TGDropDeck"


def selftest():  # noqa: C901
    """Prove the packaged build actually works. Run with --selftest.

    Every check here is something that fails SILENTLY when frozen: a demo pack
    that did not get copied loads as an empty board, a missing cryptography
    reports every update unavailable forever, a missing accessible_output2
    means the app simply never speaks, and a sound card that is not there
    leaves a soundboard that looks perfect and plays nothing. None of those
    raise, so none of them show up in a build log.
    """
    import os
    import tempfile
    problems, notes = [], []

    notes.append("version: %s" % C.APP_VERSION)

    try:
        from dropdeck import appupdate
        if "REPLACE" in appupdate.PUBLIC_KEY_B64:
            problems.append("no app-update key baked into this build")
        else:
            import base64
            appupdate._verify(b"probe", base64.b64encode(bytes(64)).decode())
            notes.append("app updates: verification working, key %s..."
                         % appupdate.PUBLIC_KEY_B64[:12])
        notes.append("app update channel: %s"
                     % ("live" if appupdate.is_frozen() else
                        "source build, correctly disabled"))
    except RuntimeError as exc:
        problems.append("app update verification broken: %s" % exc)
    except Exception as exc:
        problems.append("app update check raised: %r" % exc)

    from dropdeck import globalhotkeys
    ok = globalhotkeys.parse("Ctrl+Alt+F9")
    if not ok:
        problems.append("global hotkeys cannot parse a valid combination")
    if globalhotkeys.parse("F9") is not None:
        problems.append("global hotkeys would register a bare key, which would "
                        "take it from every other program")
    notes.append("global hotkeys: parser working")

    from dropdeck import speech
    notes.append("speech: %s" % ("available" if speech.Speaker().available
                                 else "not available (app still runs)"))

    # The MPEG-4 family rides on FFmpeg, bundled through PyAV, and a build
    # that failed to collect it looks completely normal until somebody adds an
    # m4a and is told the app cannot play it. Decode a couple of frames rather
    # than only importing: the import can succeed with the DLLs missing.
    from dropdeck import audiofile
    if not audiofile.has_fallback():
        problems.append("no decoder for m4a, aac, wma or opus in this build. "
                        "PyAV did not get collected")
    else:
        try:
            av = audiofile.av_module()
            if av is None:
                raise RuntimeError("PyAV is here but will not import")
            notes.append("extra formats: FFmpeg %s, %d in total"
                         % (".".join(str(n) for n in av.library_versions
                                     ["libavcodec"]),
                            len(audiofile.supported_extensions())))
        except Exception as exc:
            problems.append("PyAV is in the build but unusable: %r" % exc)
    # Video streaming. Both halves are things a FROZEN build can lose without
    # the source noticing: the H.264 encoder lives in FFmpeg's DLLs, and the
    # face model is a data file PyInstaller has to be told about. Losing
    # either looks like nothing at all until somebody tries to go live.
    try:
        from dropdeck import streamout
        from dropdeck import constants as _C
        import numpy as _np
        import io as _io
        buf = _io.BytesIO()
        container = av.open(buf, mode="w", format="flv")
        stream = container.add_stream(_C.RTMP_VIDEO_ENCODER, rate=_C.RTMP_FPS)
        stream.width, stream.height = 320, 180
        stream.pix_fmt = "yuv420p"
        stream.bit_rate = 600_000
        stream.options = streamout._video_options(_C.RTMP_VIDEO_ENCODER,
                                                  _C.RTMP_FPS, 600)
        blank = _np.zeros((180, 320, 3), dtype=_np.uint8)
        for index in range(3):
            picture = av.VideoFrame.from_ndarray(blank, format="rgb24")
            picture = picture.reformat(format="yuv420p")
            picture.pts = index
            for packet in stream.encode(picture):
                container.mux(packet)
        for packet in stream.encode():
            container.mux(packet)
        container.close()
        notes.append("video streaming: %s encodes, RTMP available"
                     % _C.RTMP_VIDEO_ENCODER)
    except Exception as exc:
        problems.append("the video encoder does not work in this build: %r"
                        % exc)
    try:
        # ACTUALLY WRITE ONE, and read it back. Encoding to RTMP working does
        # not prove the MP4 muxer is in this build, and a missing muxer is
        # the exact shape of fault this app has shipped before: the library
        # imports, the feature does nothing, nothing raises. So this writes a
        # real fragmented MP4 with both streams, decodes it, and checks the
        # colour tag survived, which is the thing that was silently wrong on
        # every stream until 3.5.0.
        import fractions as _fr
        import tempfile as _tf
        import numpy as _np
        import av as _av
        from dropdeck import streamout as _so
        _path = os.path.join(_tf.mkdtemp(), "selftest.mp4")
        _handle = open(_path, "wb", buffering=0)
        _c = _av.open(_handle, mode="w", format="mp4", options={
            "movflags": "frag_custom+empty_moov+default_base_moof",
            "frag_duration": "1000000", "flush_packets": "1"})
        _a = _c.add_stream("aac", rate=48000)
        _v = _c.add_stream("libx264", rate=30)
        _v.width, _v.height, _v.pix_fmt = 160, 120, "yuv420p"
        _so._tag_colour(_v)
        _v.time_base = _fr.Fraction(1, 30)
        _v.options = {"crf": "30", "preset": "ultrafast", "threads": "1"}
        _c.start_encoding()
        for _i in range(6):
            _f = _av.VideoFrame.from_ndarray(
                _np.zeros((120, 160, 3), dtype=_np.uint8), format="rgb24")
            _f = _f.reformat(format="yuv420p",
                             dst_colorspace=_C.RTMP_COLOURSPACE)
            _f.pts, _f.time_base = _i, _fr.Fraction(1, 30)
            for _p in _v.encode(_f):
                _c.mux(_p)
        for _p in _v.encode(None):
            _c.mux(_p)
        for _p in _a.encode(None):
            _c.mux(_p)
        _c.close()
        _handle.close()
        _back = _av.open(_path)
        _vs = [x for x in _back.streams if x.type == "video"][0]
        _tagged = _vs.codec_context.colorspace
        _n = sum(1 for _ in _back.decode(_vs))
        _back.close()
        if _n < 1:
            problems.append("a recorded MP4 has no frames in it")
        elif int(_tagged) != 1:
            problems.append("a recorded MP4 is not tagged BT.709, it says %s"
                            % _tagged)
        else:
            notes.append("video recording: MP4 writes and reads back, "
                         "%d frames, tagged BT.709" % _n)
    except Exception as exc:
        problems.append("video recording does not work in this build: %r"
                        % exc)
    try:
        # Going live over rtmps drives FFmpeg's own DLL through ctypes, found
        # by asking Windows which one PyAV loaded, and checks certificates
        # against the Windows store. Both are things a frozen build can lose
        # with nothing raised until somebody presses Ctrl+B on YouTube.
        from dropdeck import rtmpsrelay as _relay
        notes.append(_relay.selftest())
    except Exception as exc:
        problems.append("secure streaming cannot work in this build, so "
                        "YouTube and Facebook would be refused: %r" % exc)
    # The ASIO half of PortAudio is a second DLL that nothing imports, so a
    # build can lose it and look perfect. Really asked, in a child process of
    # this same build, which is how the app asks.
    try:
        from dropdeck import asiohost as _asio
        _found, _why = _asio.probe()
        if _why:
            raise RuntimeError(_why)
        notes.append("ASIO: working, %d installed, %d answered"
                     % (len(_asio.drivers()), len(_found)))
    except Exception as exc:
        problems.append("ASIO cannot work in this build: %r" % exc)
    try:
        from dropdeck import overlay as _overlay
        if not _overlay.available():
            problems.append("text cannot be drawn in this build: %s"
                            % _overlay.why_unavailable())
        else:
            # ACTUALLY DRAW. Pillow imports perfectly happily with none of
            # its native modules present, and then quietly renders nothing:
            # the first 3.5.0 build shipped exactly that, because an old
            # --exclude-module PIL beat the new --collect-all. Opening a
            # font and putting a tile on a frame is the only check that
            # would have caught it.
            _tile = _overlay.render_tile("Test 09:41", 320, 80, 40)
            if _tile is None:
                problems.append("the text renderer produced nothing, so the "
                                "card and the overlay would both be empty")
            else:
                import numpy as _np3
                _ink = int(_np3.asarray(_tile)[:, :, 3].max())
                if _ink < 200:
                    problems.append("the text renderer drew nothing visible")
                else:
                    notes.append("screen text: working, %s"
                                 % _C.FONT_BOLD)
    except Exception as exc:
        problems.append("screen text raised in this build: %r" % exc)
    try:
        # The shot check needs Pillow's JPEG ENCODER, which is a different
        # native module from the FreeType one the text check above proves.
        # Same lesson as 3.5.0's first build: prove a bundled library WORKS,
        # never that it imports, because Pillow imports perfectly well with
        # none of its native modules present and simply answers None.
        import numpy as _np4
        from dropdeck import vision as _vision
        _shot = _np4.zeros((64, 96, 3), dtype=_np4.uint8)
        _shot[:, :] = (30, 60, 120)
        _jpeg = _vision.as_jpeg(_shot)
        if not _jpeg or _jpeg[:2] != bytes((0xFF, 0xD8)):
            problems.append("the shot check cannot turn a frame into a JPEG "
                            "in this build, so it could never send one")
        else:
            _who = _vision.providers_with_keys()
            notes.append("shot check: encoder working, %s"
                         % (", ".join(_who) + " set up" if _who
                            else "no key set up yet"))
    except Exception as exc:
        problems.append("the shot check raised in this build: %r" % exc)
    try:
        from dropdeck import screen as _screen
        if not _screen.available():
            problems.append("the screen cannot be captured in this build: %s"
                            % _screen.why_unavailable())
        else:
            # Actually take one, rather than only checking the DLLs loaded.
            # It is all ctypes, so a wrong argument type fails at the call
            # and not at the import, which is exactly the failure a frozen
            # build would hide.
            shot = _screen.ScreenSource(_C.SCREEN_ALL, 320, 180, 5)
            shot.start()
            got = shot.wait_ready(4.0)
            frame = shot.frame(320, 180) if got else None
            shot.close()
            if frame is None:
                problems.append("the screen would not be captured: %s"
                                % (shot.error or "no picture came back"))
            else:
                offered = len(_screen.screens())
                notes.append("screen capture: working, %d choice%s offered"
                             % (offered, "" if offered == 1 else "s"))
    except Exception as exc:
        problems.append("screen capture raised in this build: %r" % exc)
    try:
        # **Read the real registry, not an import.** Every endpoint on the
        # machine, with the format Windows has it set to. A build that lost
        # winreg would answer an empty list here rather than raising, so the
        # check is that it found SOMETHING and could parse a format out of
        # it, which is the difference between the module loading and the
        # feature working.
        from dropdeck import endpoints as _endpoints
        found = _endpoints.endpoints()
        readable = [p for p in found if p.known]
        if not found:
            problems.append("no sound endpoints could be read out of "
                            "Windows, so the cable check can say nothing")
        elif not readable:
            problems.append("%d sound endpoints were found and not one of "
                            "them would give up its format" % len(found))
        else:
            pairs = _endpoints.two_sided(found)
            notes.append("cable check: %d endpoints read, %d with a format, "
                         "%d two sided"
                         % (len(found), len(readable), len(pairs)))
    except Exception as exc:
        problems.append("the cable check raised in this build: %r" % exc)
    try:
        # The tone and the judgement, with no sound card involved. This is
        # the arithmetic the Test the cable button stands on: a tone made at
        # a known level has to read back at the level the maths says, or
        # every verdict it gives is a number out of a broken meter.
        from dropdeck import cabletest as _cabletest
        import numpy as _np3
        rate = 48000
        seconds = _np3.arange(rate) / rate
        made = (_cabletest.TONE_LEVEL
                * _np3.sin(2 * _np3.pi * _cabletest.TONE_HZ * seconds)
                ).astype(_np3.float32)
        want = 20.0 * _np3.log10(_cabletest.TONE_LEVEL)
        got = _cabletest.level_at(made, rate)
        verdict = _cabletest.judge(made, rate)
        silent = _cabletest.judge(_np3.zeros(rate, _np3.float32), rate)
        if abs(got - want) > 0.5:
            problems.append("the cable meter reads %.1f where it should read "
                            "%.1f, so its verdicts cannot be trusted"
                            % (got, want))
        elif not verdict.ok or silent.ok:
            problems.append("the cable test judged a clean tone %s and "
                            "silence %s" % (verdict.ok, silent.ok))
        else:
            with _cabletest._Apartment() as room:
                room_ok = room is not None
            notes.append("cable test: meter within %.2f dB, verdicts right, "
                         "apartment %s" % (abs(got - want),
                                           "opens" if room_ok else "did not"))
    except Exception as exc:
        problems.append("the cable test raised in this build: %r" % exc)
    try:
        from dropdeck import framing
        if framing.available():
            watcher = framing.Framer(level=framing.FRAMING_OFF)
            import numpy as _np2
            watcher.measure(_np2.zeros((180, 320, 3), dtype=_np2.uint8))
            if watcher.error:
                problems.append("the face detector is here but will not run: "
                                "%s" % watcher.error)
            else:
                notes.append("camera framing: detector and model both load")
        else:
            problems.append("camera framing is unavailable in this build: %s"
                            % framing.why_unavailable())
    except Exception as exc:
        problems.append("camera framing raised in this build: %r" % exc)

    try:
        import mutagen                                   # noqa: F401
        notes.append("tags: mutagen available, so artist and title are read")
    except Exception:
        problems.append("no mutagen, so the playlist would fall back to file "
                        "names for every track")

    app = wx.App(redirect=False)
    frame = DropDeckFrame()
    notes.append("window: %s" % frame.GetTitle())
    if not frame.GetIcons().GetIconCount():
        problems.append("the window has no icon")
    notes.append("window icon sizes: %d" % frame.GetIcons().GetIconCount())

    filled = sum(1 for s in frame.board.slots if s.filepath)
    notes.append("slots with a sound: %d of %d" % (filled, len(frame.board.slots)))
    if filled == 0:
        problems.append("no sounds loaded - the demo pack did not ship "
                        "alongside the executable")

    try:
        from dropdeck.mixer import output_devices
        devices = output_devices()
        notes.append("audio devices: %d" % len(devices))
        if not devices:
            problems.append("no audio output device was found")
    except Exception as exc:
        devices = []
        notes.append("audio devices: could not enumerate (%r)" % exc)

    # The sources list reaches past visible windows by enumerating WASAPI
    # audio sessions through COM. If that stopped working in a frozen build
    # nothing would raise: the list would quietly fall back to windows alone,
    # and every screen reader would disappear from it again. Which is how it
    # was before 3.2.2, and it looked completely normal.
    try:
        from dropdeck import proccapture
        if not proccapture.supported():
            notes.append("program capture: not available on this Windows")
        else:
            sessions = proccapture.audio_sessions()
            entries = proccapture.running_programs()
            kinds = sorted({e["kind"] for e in entries})
            notes.append("audio sources: %d programs, kinds %s, %d sessions"
                         % (len(entries), ",".join(kinds), len(sessions)))
            if devices and not sessions:
                problems.append(
                    "no audio sessions were found, so the sources list has "
                    "fallen back to visible windows and no screen reader "
                    "will appear in it")
            readers = [e["name"] for e in entries if e["kind"] == "reader"]
            notes.append("screen readers found: %s"
                         % (", ".join(readers) if readers else "none running"))
    except Exception as exc:
        problems.append("the sources list raised: %r" % exc)

    # 3.8.3. The three answers to "Ctrl+M does nothing", proved to WORK in
    # this build rather than to import. Each is ctypes or winreg underneath,
    # and each would fail by answering "unknown" for ever, which says nothing.
    try:
        from dropdeck import micdiag, errorlog
        free = micdiag.held_elsewhere(
            micdiag.MOD_CONTROL | micdiag.MOD_ALT | micdiag.MOD_SHIFT, 0x7A)
        if free is None:
            problems.append("the key check cannot ask Windows in this build, "
                            "so a taken Ctrl+M would never be named")
        state = micdiag.privacy()[0]
        keys = frame._app_keys()
        taken = frame._keys_taken_elsewhere()
        notes.append("microphone checks: key probe working, %d keys, taken "
                     "elsewhere: %s; privacy %s"
                     % (len(keys), ", ".join(taken) or "none", state))
        if not any(label == "Alt+Shift+M" for label, _m, _v in keys):
            problems.append("Alt+Shift+M is not bound, so there is no second "
                            "way to the microphone")
        if micdiag.explain("[Windows WASAPI error -2004287478]") != \
                micdiag.IN_USE:
            problems.append("the microphone's error codes are not being read")
        log = errorlog.log_path()
        if not log or not os.path.isdir(os.path.dirname(log)):
            problems.append("there is nowhere to write the error log")
    except Exception as exc:
        problems.append("the microphone checks raised: %r" % exc)

    try:
        frame.mixer.close()
    except Exception:
        pass
    frame.Destroy()

    report = ["  " + line for line in notes] + [""]
    report += ["PROBLEM: %s" % p for p in problems]
    report.append("SELFTEST FAILED" if problems else "SELFTEST PASSED")
    text = "\n".join(report)

    # A windowed build has nowhere to print to, so always write the report to a
    # file as well. Without this the packaged app can only be tested by looking
    # at it, which defeats the point.
    out = None
    for i, arg in enumerate(sys.argv):
        if arg == "--selftest-out" and i + 1 < len(sys.argv):
            out = sys.argv[i + 1]
    if out is None:
        out = os.path.join(tempfile.gettempdir(), "dropdeck-selftest.txt")
    try:
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(text + "\n")
    except OSError:
        pass
    print(text)
    return 1 if problems else 0


class DropDeckApp(wx.App):
    def __init__(self, instance, **kw):
        self.instance = instance
        super().__init__(**kw)

    def OnInit(self):
        self.SetAppName(C.APP_NAME)
        self.SetVendorName(C.VENDOR)
        frame = DropDeckFrame()
        # Mark this window as the one a second launch should reopen.
        self.instance.tag_window(frame)
        frame.Show()
        self.SetTopWindow(frame)
        return True


def finish_update():
    """Replace the copy that asked us to, then start it and get out of the way.

    This runs in the NEWLY unpacked copy, started by the old one with
    --finish-update, and it is the only way a portable copy can replace
    itself: Windows will not let a running executable be overwritten, so the
    new one does the writing while the old one is closing.

    No window, no wx, and no single instance mutex: the app that starts
    afterwards needs both of those and this must not be holding either.
    """
    import os
    from dropdeck import appupdate

    at = sys.argv.index(appupdate.FINISH_FLAG)
    target, pid = sys.argv[at + 1], sys.argv[at + 2]
    ok, message = appupdate.finish_update(target, pid)
    if not ok:
        # It failed and put things back, so the copy in that folder still
        # works. The reason is written where somebody will find it, because
        # there is no window here to say it in.
        try:
            note = os.path.join(target, "update-did-not-finish.txt")
            with open(note, "w", encoding="utf-8") as handle:
                handle.write(message + "\n")
        except OSError:
            pass
    appupdate.relaunch(target)
    return 0 if ok else 1


def main():
    from dropdeck import appupdate
    if appupdate.FINISH_FLAG in sys.argv:
        import os
        os._exit(finish_update())
    from dropdeck import asiohost
    if asiohost.PROBE_FLAG in sys.argv:
        # This app again, only to load the ASIO drivers and say what they
        # have, so a driver that hangs or crashes takes this copy and not
        # the show. A hard exit: a driver may not let go of the process.
        import os
        os._exit(asiohost.probe_main(
            sys.argv[sys.argv.index(asiohost.PROBE_FLAG) + 1],
            timing=asiohost.TIMING_FLAG in sys.argv))
    if "--selftest" in sys.argv:
        import os
        try:
            code = selftest()
        except Exception:
            import traceback
            traceback.print_exc()
            code = 1
        sys.stdout.flush()
        # Hard exit, on purpose. The selftest builds a real frame but never
        # runs MainLoop, so wx.App is still alive when the interpreter starts
        # unwinding, and the frozen build segfaults in that teardown - after
        # passing, with the report already written, which turns a green run
        # into exit 139. Closing the app normally is clean (verified); this
        # path is the one that is not, and it has nothing left to do.
        os._exit(code)
    # A windowed build has no console, so anything a key handler raises would
    # otherwise vanish, and the key would simply do nothing. See errorlog.py.
    from dropdeck import errorlog
    errorlog.install()
    # One copy at a time. Two soundboards open at once is not just clutter -
    # they fight over the same board file and both hold the audio device, so
    # the second one can silently fail to make any sound at all.
    instance = SingleInstance(INSTANCE_SLUG)
    if instance.already_running:
        if instance.raise_existing():
            return 0
        wx.MessageBox(
            "%s is already running.\n\nPress Alt+Tab to switch to it."
            % C.APP_NAME, C.APP_NAME, wx.OK | wx.ICON_INFORMATION)
        return 0

    app = DropDeckApp(instance, redirect=False)
    app.MainLoop()
    instance.release()
    return 0


if __name__ == "__main__":
    sys.exit(main())
