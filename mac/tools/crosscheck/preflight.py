# The repository root is on the path already, put there by cross_check.py.
import itertools
from dropdeck import constants as C
from dropdeck import preflight as P
from dropdeck import streamout


class Board:
    """Only the attributes preflight.check actually reads."""
    def __init__(self, live_to, video_server, stream_mic, stream_titles,
                 text_places=None):
        self.live_to = live_to
        self.video_server = video_server
        self.stream_mic = stream_mic
        self.stream_titles = stream_titles
        self.text_places = text_places or {}


out = []

# ---------------------------------------------------------------- labels ---
for key in ("icecast", "shoutcast", "youtube", "facebook", "restream", "rtmp",
            "nonsense", ""):
    out.append("label|%s|%s" % (key, streamout.server_label(key)))
    out.append("isrtmp|%s|%s" % (key, streamout.is_rtmp(key)))

for url in ("rtmps://a.rtmps.youtube.com/live2/abcd-key",
            "rtmp://live.restream.io/live", "http://radio.example.com:8000",
            "not a url", "", "rtmps://live-api-s.facebook.com:443/rtmp/FB-1-key",
            "live.example.com/app/KEY"):
    out.append("host|%s|%s" % (url, streamout.host_label(url)))

# -------------------------------------------------------- bitrate advice ---
for server in ("facebook", "youtube", "restream", "rtmp"):
    for (w, h, fps) in ((1920, 1080, 60), (1920, 1080, 30), (1280, 720, 60),
                        (1280, 720, 30), (854, 480, 30), (640, 360, 30),
                        (1024, 576, 25)):
        for vb in (400, 500, 1500, 2500, 4000, 6000, 12000):
            for ab in (128, 320):
                got = streamout.bitrate_advice(server, w, h, fps, vb, ab)
                out.append("advice|%s|%d|%d|%d|%d|%d|%s"
                           % (server, w, h, fps, vb, ab, got))

# ------------------------------------------------------------ where it goes ---
# W382-04..06: the video channel's own name is a separate axis, and the radio
# station's name must never be said about a video platform. Servers "" and
# "nonsense" reach the branches with no platform label.
for video in (False, True):
    for name in ("", "Blindside Radio"):
        for channel in ("", "Tony Gebhard", "  "):
            for server in ("icecast", "shoutcast", "youtube", "facebook",
                           "restream", "rtmp", "", "nonsense"):
                for host in ("", "radio.example.com",
                             "rtmps://a.rtmps.youtube.com/live2/k",
                             "rtmp://live.example.com/app/KEY"):
                    s = {"server": server, "host": host, "name": name,
                         "video_name": channel, "mount": "/live"}
                    out.append("goes|%s|%s|%s|%s|%s|%s"
                               % (video, name, channel, server, host,
                                  P.where_it_goes(s, video)))

# --------------------------------------------------------- picture words ---
for kind in C.PICTURE_SOURCES:
    for cam in ("", "MacBook Pro Camera"):
        for pf in ("", "/tmp/nope/art.png"):
            for name in ("", "Tony's Tunes"):
                s = {"picture": kind, "camera": cam, "picture_file": pf,
                     "name": name, "stream_name": ""}
                out.append("pic|%s|%s|%s|%s|%s"
                           % (kind, cam, pf, name, P._picture_words(s)))

# -------------------------------------------------- going live warning ---
for live_to in C.LIVE_TO:
    for vs in ("youtube", "facebook", "restream", "rtmp", ""):
        out.append("warn|%s|%s|%s"
                   % (live_to, vs, P.going_live_warning(Board(live_to, vs, True, True))))

# --------------------------------------------------------- the whole check ---
n = 0
for live_to in C.LIVE_TO:
    for server, host in (("icecast", ""), ("icecast", "radio.example.com"),
                         ("youtube", ""),
                         ("youtube", "rtmps://a.rtmps.youtube.com/live2/key"),
                         ("facebook", "rtmps://live-api-s.facebook.com:443/rtmp/k"),
                         ("restream", "rtmp://live.restream.io/live")):
        for password in ("", "secret"):
            for picture in C.PICTURE_SOURCES:
                for mic in (True, False):
                    for titles in (True, False):
                        for audio_running in (True, False):
                            for mic_open in (True, False):
                                for screen_ready in (True, False):
                                    n += 1
                                    if n % 7:      # a seventh of the grid, still 700+
                                        continue
                                    s = {
                                        "server": server, "host": host,
                                        "mount": "/live", "name": "Blindside Radio",
                                        "password": password, "format": "mp3",
                                        "bitrate": 128, "picture": picture,
                                        "picture_file": "/tmp/nope/art.png",
                                        "camera": "MacBook Pro Camera",
                                        "video_width": 1280, "video_height": 720,
                                        "video_fps": 30, "video_bitrate": 2500,
                                    }
                                    b = Board(live_to, server, mic, titles)
                                    pf = P.check(s, b, audio_running=audio_running,
                                                 mic_open=mic_open,
                                                 screen_ready=screen_ready,
                                                 screen_reason="")
                                    out.append("check|%d|%s|%s|%s" % (
                                        n, pf.target, pf.blocked, pf.spoken()))
                                    for note in pf.notes:
                                        out.append("  note|%s|%s|%s"
                                                   % (note.level, note.fix, note.text))
                                    out.append("  summary|%s" % pf.summary())
# ------------------------------------------------------ picture notes ---
# W381-15: the picture half of the pre-flight on its own, for Ctrl+Shift+R as
# well as the stream, and on a board pointed at a radio station.
for consumer in (P.FOR_STREAM, P.FOR_RECORDING):
    for picture in C.PICTURE_SOURCES:
        for cam in ("", "MacBook Pro Camera"):
            for pf in ("", "/tmp/nope/art.png"):
                for titles in (True, False):
                    for screen_ready in (True, False):
                        s = {"picture": picture, "camera": cam, "picture_file": pf,
                             "name": "Blindside Radio", "video_width": 1280,
                             "video_height": 720}
                        b = Board(C.LIVE_TO_AUDIO, "", True, titles)
                        notes = P.picture_notes(s, b, screen_ready=screen_ready,
                                                screen_reason="",
                                                consumer=consumer)
                        out.append("picnotes|%s|%s|%s|%s|%s|%s|%d"
                                   % (consumer, picture, cam, pf, titles,
                                      screen_ready, len(notes)))
                        for note in notes:
                            out.append("  note|%s|%s|%s"
                                       % (note.level, note.fix, note.text))

# ---------------------------------------------------------- note order ---
# W381-16: the grid above never produces the titles note and the bitrate
# advice together, so the order between them was never exercised. 400 kbps
# with titles off does. Notes only: the summary line is where_it_goes, which
# is a separate question.
# YouTube is in since the Mac has the Windows 3.8.4 auto start wording
# (W384-11), which is the going live warning at the end of its notes.
for server, host in (("youtube", "rtmps://a.rtmps.youtube.com/live2/k"),
                     ("facebook", "rtmps://live-api-s.facebook.com:443/rtmp/k"),
                     ("restream", "rtmp://live.restream.io/live")):
    for titles in (True, False):
        for vb in (400, 2500):
            s = {"server": server, "host": host, "mount": "/live",
                 "name": "Blindside Radio", "password": "secret",
                 "format": "mp3", "bitrate": 128, "picture": C.PICTURE_CARD,
                 "picture_file": "", "camera": "",
                 "video_width": 1280, "video_height": 720, "video_fps": 30,
                 "video_bitrate": vb}
            b = Board(C.LIVE_TO_VIDEO, server, True, titles)
            pf = P.check(s, b)
            out.append("order|%s|%s|%d|%d" % (server, titles, vb, len(pf.notes)))
            for note in pf.notes:
                out.append("  note|%s|%s|%s" % (note.level, note.fix, note.text))
# ------------------------------------------------------------ held keys ---
# Windows 4.0.0: a kept key goes only to the server it was saved for.
for held in ("another host", "not tied"):
    for host in ("", "rtmp://new.example/live/KEY",
                 "rtmps://a.rtmps.youtube.com/live2"):
        for tied in ("", "rtmps://old.example/live"):
            s = {"host": host, "key_held": held, "key_tied_to": tied}
            out.append("held|%s|%s|%s|%s"
                       % (held, host, tied, P.held_key_sentence(s)))
for host in ("", "rtmp://new.example/live/KEY"):
    out.append("unconfirmed|%s|%s"
               % (host, P.unconfirmed_key_sentence({"host": host})))
for held, unconfirmed, password in (("another host", False, ""),
                                    ("not tied", False, ""),
                                    ("", True, "secret")):
    s = {"server": "rtmp", "host": "rtmp://new.example/live", "mount": "",
         "name": "", "password": password, "format": "aac", "bitrate": 128,
         "picture": C.PICTURE_CARD, "picture_file": "", "camera": "",
         "video_width": 1280, "video_height": 720, "video_fps": 30,
         "video_bitrate": 2500, "key_held": held,
         "key_tied_to": "rtmp://old.example/live",
         "key_unconfirmed": unconfirmed}
    b = Board(C.LIVE_TO_VIDEO, "rtmp", True, True)
    pf = P.check(s, b)
    out.append("keyorder|%s|%s|%d" % (held, unconfirmed, len(pf.notes)))
    for note in pf.notes:
        out.append("  note|%s|%s|%s" % (note.level, note.fix, note.text))
print("\n".join(out))
